-- Pushes one CoCoCo order into Durst Workflow: its customer as a company, the
-- order as a print order, each job with artwork as a print order item and
-- each artwork file as a motif. What was sent is kept in state, saved after
-- every Workflow write, so a run that fails part-way resumes where it stopped.
--
-- Order state (order_sent, key order:<cocoId>):
--   { id, fingerprint, cancelled, items = { [jobId] = { id, fingerprint } },
--     motifs = { [fileId] = { id, item = jobId, fingerprint, retired } } }
-- `fingerprint` is "<order fields checksum>/<whole order checksum>": the first
-- part tells whether the order's own fields changed, the whole whether
-- anything did. A motif in production whose file changed or left is kept
-- under "<fileId>@<motifId>" (retired once marked replaced), so the file's
-- new motif can take the file's key.
--
-- A create marker (create_pending, key pending:order:<cocoId> or
-- pending:customer:<cocoId>) is stored before a print order or company is
-- created and cleared once its state is saved. Found on a later run, it means
-- the create may have reached Workflow without its answer: the order is
-- looked for by externalId and adopted; the customer is blocked until
-- rebuild_state matches it.

local sync = ctx.script.load("sync")
local v1 = ctx.script.load("v1")
local mapping = ctx.script.load("mapping")
local substrates = ctx.script.load("substrates")

local M = {}

M.CUSTOMER_SCHEMA = "customer_sent"
M.ORDER_SCHEMA = "order_sent"
M.RECOVERY_KEY = "recovery"
M.RECOVERY_SCHEMA = "recovery_state"
M.PENDING_SCHEMA = "create_pending"

local CANCEL_NOTE = "CANCELLED in CoCoCo."

local function present(value)
  if value == nil or json.isnull(value) then return nil end
  return value
end

local function has_artwork(component)
  for _, file in ipairs(present(component.artworkFiles) or {}) do
    if file.usageRole == "ARTWORK" then return true end
  end
  return false
end

-- The order's jobs that carry artwork, in line order, each once, with the
-- line that brought it and the substrate of its first component with artwork.
local function jobs_of(order)
  local list, seen = {}, {}
  for _, line in ipairs(present(order.orderLines) or {}) do
    local job = present(line.job)
    if type(job) == "table" and present(job.id) ~= nil and not seen[tostring(job.id)] then
      for _, component in ipairs(present(job.components) or {}) do
        if has_artwork(component) then
          seen[tostring(job.id)] = true
          list[#list + 1] = { line = line, job = job, substrate = present(component.desiredSubstrateId) }
          break
        end
      end
    end
  end
  return list
end

-- The Workflow id stored for the CoCoCo record `record` ({ id }), or nil.
local function mapped(map, record)
  record = present(record)
  if type(record) ~= "table" or present(record.id) == nil then return nil end
  return (map or {})[tostring(record.id)]
end

local function order_part(fingerprint)
  if type(fingerprint) ~= "string" then return nil end
  return string.match(fingerprint, "^([^/]*)/")
end

local function copy_fields(source)
  local out = {}
  for k, v in pairs(source) do out[k] = v end
  return out
end

local function returned_id(answer, what)
  if type(answer) ~= "table" or present(answer.id) == nil then
    error("durst push: Workflow returned no id for " .. what)
  end
  return answer.id
end

-- ---------------------------------------------------------------- Markers

local function pending_key(kind, id) return "pending:" .. kind .. ":" .. tostring(id) end

M.pending_key = pending_key

local function pending(kind, id)
  return sync.get_state(pending_key(kind, id), M.PENDING_SCHEMA).kind ~= nil
end

local function clear_pending(kind, id)
  local ok, err = ctx.store.delete(pending_key(kind, id), M.PENDING_SCHEMA)
  if not ok then error("durst push: create marker clear failed: " .. tostring(err)) end
end

M.clear_pending = clear_pending

-- Runs a Workflow create under a marker. Workflow answered with a 4xx, so
-- created nothing, when the error says so: the marker is cleared then.
local function marked_create(kind, id, create, body)
  sync.put_state(pending_key(kind, id), { kind = kind }, M.PENDING_SCHEMA)
  local ok, answer = pcall(create, body)
  if not ok then
    if string.match(tostring(answer), "returned HTTP 4%d%d") then clear_pending(kind, id) end
    error(answer, 0)
  end
  return answer
end

-- ---------------------------------------------------------------- Customer

-- Records the ids Workflow returned for a company: contacts by externalId,
-- addresses by position (Workflow returns them in the order sent).
local function remember_company(state, customer, answer)
  state.id = returned_id(answer, "customer " .. tostring(customer.id))
  state.contacts = {}
  for _, contact in ipairs(present(answer.contacts) or {}) do
    if present(contact.externalId) ~= nil and present(contact.id) ~= nil then
      state.contacts[tostring(contact.externalId)] = contact.id
    end
  end
  state.addresses = {}
  local returned = present(answer.addresses) or {}
  for index, address in ipairs(present(customer.addresses) or {}) do
    local got = returned[index]
    if type(got) == "table" and present(got.id) ~= nil then state.addresses[tostring(address.id)] = got.id end
  end
end

M.remember_company = remember_company

-- Creates or updates the order's customer. Returns its state and, on a dry
-- run for a customer not in Workflow yet, the body that would be created.
-- Returns (nil, nil, true) when an earlier create of it was interrupted: the
-- customer is then blocked rather than created a second time.
local function push_customer(customer, result, dry)
  customer = present(customer)
  if type(customer) ~= "table" or present(customer.id) == nil then return {}, nil end
  local key = "customer:" .. tostring(customer.id)
  local state = sync.get_state(key, M.CUSTOMER_SCHEMA)
  local body = mapping.company(customer)
  local fingerprint = mapping.checksum(body)
  if dry then
    if state.id == nil then return state, body end
    return state, nil
  end
  if state.id == nil then
    if pending("customer", customer.id) then
      local recovery = sync.get_state(M.RECOVERY_KEY, M.RECOVERY_SCHEMA)
      recovery.blocked = recovery.blocked or {}
      recovery.blocked[tostring(customer.id)] = true
      sync.put_state(M.RECOVERY_KEY, recovery, M.RECOVERY_SCHEMA)
      return nil, nil, true
    end
    remember_company(state, customer, marked_create("customer", customer.id, v1.company_create, body))
  elseif state.fingerprint ~= fingerprint then
    -- Carry the Workflow ids so contacts and addresses are updated in place.
    body.id = state.id
    for _, contact in ipairs(body.contacts) do contact.id = (state.contacts or {})[tostring(contact.externalId)] end
    for index, address in ipairs(body.addresses) do
      address.id = (state.addresses or {})[tostring(customer.addresses[index].id)]
    end
    remember_company(state, customer, v1.company_update(state.id, body))
  else
    return state, nil
  end
  local created = state.fingerprint == nil
  state.fingerprint = fingerprint
  result.writes = result.writes + 1
  sync.put_state(key, state, M.CUSTOMER_SCHEMA)
  if created then clear_pending("customer", customer.id) end
  return state, nil
end

-- ---------------------------------------------------------------- Building

-- The Workflow bodies for an order: { order, orderFingerprint, fingerprint,
-- items = { { key, body, fingerprint, motifs = { { key, body, fingerprint } } } } }.
-- Files that cannot be linked are added to result.skipped.
local function build(order, cfg, customer, result)
  local refs = {
    customer = customer.id,
    billingAddress = mapped(customer.addresses, order.billingAddress),
    deliveryContact = mapped(customer.contacts, order.contact),
    deliveryAddress = mapped(customer.addresses, order.shippingAddress),
    orderDeliveryDate = present(order.requiredDeliveryDate),
  }
  local built = { order = mapping.order(order, refs), items = {} }
  built.orderFingerprint = mapping.checksum(built.order)
  local parts = { built.orderFingerprint }
  for _, entry in ipairs(jobs_of(order)) do
    local itemRefs = {
      deliveryContact = refs.deliveryContact,
      deliveryAddress = refs.deliveryAddress,
      orderDeliveryDate = refs.orderDeliveryDate,
    }
    if entry.substrate ~= nil then itemRefs.substrate = substrates.workflow_id(entry.substrate) end
    local body = mapping.item(entry.line, entry.job, itemRefs, cfg)
    local item = { key = tostring(entry.job.id), body = body, fingerprint = mapping.checksum(body), motifs = {} }
    -- A CoCoCo substrate with no Workflow substrate linked: reported when sent.
    if entry.substrate ~= nil and itemRefs.substrate == nil then item.unlinked = tostring(entry.substrate) end
    parts[#parts + 1] = "item " .. item.key .. " " .. item.fingerprint
    for _, component in ipairs(present(entry.job.components) or {}) do
      local motifs, skipped = mapping.motifs(component, cfg)
      for _, motif in ipairs(motifs) do
        local m = { key = tostring(motif.key), body = motif.body, fingerprint = mapping.checksum(motif.body) }
        item.motifs[#item.motifs + 1] = m
        parts[#parts + 1] = "motif " .. m.key .. " " .. item.key .. " " .. m.fingerprint
      end
      for _, skip in ipairs(skipped) do result.skipped[#result.skipped + 1] = skip end
    end
    built.items[#built.items + 1] = item
  end
  built.fingerprint = built.orderFingerprint .. "/" .. mapping.checksum(parts)
  return built
end

-- The one-call create body: the order with its items and their motifs.
local function create_body(built)
  local body = copy_fields(built.order)
  body.printOrderItems = {}
  for _, item in ipairs(built.items) do
    local b = copy_fields(item.body)
    if #item.motifs > 0 then
      b.motifs = {}
      for _, motif in ipairs(item.motifs) do b.motifs[#b.motifs + 1] = motif.body end
    end
    body.printOrderItems[#body.printOrderItems + 1] = b
  end
  return body
end

-- What Workflow holds for a sent order: motif id -> { started }, item id ->
-- started, external ids -> records (`byExternal[jobId] = { id, motifs =
-- { [fileId] = { motif ids } } }`, to adopt records missing from state) and
-- the order's comment. A motif is started once it has production jobs; an
-- item once any of its motifs is.
local function production(remote)
  local motifs, items, byExternal = {}, {}, {}
  remote = present(remote)
  if type(remote) ~= "table" then return { motifs = motifs, items = items, byExternal = byExternal } end
  for _, item in ipairs(present(remote.printOrderItems) or {}) do
    local started = false
    local entry = { id = item.id, motifs = {} }
    for _, motif in ipairs(present(item.motifs) or {}) do
      local ids = present(motif.productionJobIds)
      local busy = type(ids) == "table" and #ids > 0
      motifs[tostring(motif.id)] = { started = busy }
      if busy then started = true end
      if present(motif.externalId) ~= nil then
        local fileKey = tostring(motif.externalId)
        entry.motifs[fileKey] = entry.motifs[fileKey] or {}
        table.insert(entry.motifs[fileKey], motif.id)
      end
    end
    items[tostring(item.id)] = started
    if present(item.externalId) ~= nil and byExternal[tostring(item.externalId)] == nil then
      byExternal[tostring(item.externalId)] = entry
    end
  end
  return { motifs = motifs, items = items, byExternal = byExternal, comment = present(remote.comment) }
end

-- ---------------------------------------------------------------- Pushing

local function not_sent(result, note)
  result.notSent[#result.notSent + 1] = note
  ctx.log.info("durst push: order " .. result.order .. ": " .. note, nil)
end

-- Notes an item sent without a substrate though its job asks for one.
local function sent_item(item, result)
  if item.unlinked ~= nil then
    not_sent(result, "item " .. item.key .. " sent without a Workflow substrate: CoCoCo substrate "
      .. item.unlinked .. " is not linked (run sync_substrates)")
  end
end

-- The Workflow id of the print order whose externalId is `id`, or nil.
local function find_order(id)
  for _, remote in ipairs(v1.orders_all()) do
    if type(remote) == "table" and present(remote.externalId) ~= nil and tostring(remote.externalId) == id
      and present(remote.id) ~= nil then
      return remote.id
    end
  end
  return nil
end

local function create_order(key, orderId, built, result)
  local answer = marked_create("order", orderId, v1.order_create, create_body(built))
  local state = { id = returned_id(answer, "the print order"), cancelled = false, items = {}, motifs = {} }
  local items, motifs, expected = {}, {}, 0
  for _, item in ipairs(built.items) do
    items[item.key] = item
    expected = expected + 1
    for _, motif in ipairs(item.motifs) do
      motifs[motif.key] = motif
      expected = expected + 1
    end
  end
  local stored = 0
  for _, item in ipairs(present(answer.printOrderItems) or {}) do
    local jobKey = tostring(item.externalId)
    if items[jobKey] ~= nil and present(item.id) ~= nil then
      state.items[jobKey] = { id = item.id, fingerprint = items[jobKey].fingerprint }
      stored = stored + 1
      for _, motif in ipairs(present(item.motifs) or {}) do
        local fileKey = tostring(motif.externalId)
        if motifs[fileKey] ~= nil and present(motif.id) ~= nil then
          state.motifs[fileKey] = { id = motif.id, item = jobKey, fingerprint = motifs[fileKey].fingerprint, retired = false }
          stored = stored + 1
        end
      end
    end
  end
  -- Anything Workflow did not echo back is created on the next run.
  if stored == expected then
    state.fingerprint = built.fingerprint
  else
    state.fingerprint = built.orderFingerprint .. "/"
  end
  result.writes = result.writes + 1
  sync.put_state(key, state, M.ORDER_SCHEMA)
  clear_pending("order", orderId)
  for _, item in ipairs(built.items) do sent_item(item, result) end
  result.action = "created"
end

local function update_order(key, state, built, cfg, result)
  local remote = production(v1.order_get(state.id))
  state.items = state.items or {}
  state.motifs = state.motifs or {}
  local function save() sync.put_state(key, state, M.ORDER_SCHEMA) end
  local function wrote()
    result.writes = result.writes + 1
    save()
  end
  local function note(text) not_sent(result, text) end
  -- Something left for a later run: the whole fingerprint is not stored, so
  -- the order is compared again.
  local deferred = false
  local production_started = false
  for _, started in pairs(remote.items) do
    if started then production_started = true end
  end

  -- Records deleted in Workflow are forgotten, so they are created again.
  local forgot = false
  for jobKey, item in pairs(state.items) do
    if remote.items[tostring(item.id)] == nil then
      state.items[jobKey] = nil
      forgot = true
    end
  end
  local known = {}
  for fileKey, motif in pairs(state.motifs) do
    if remote.motifs[tostring(motif.id)] == nil or state.items[motif.item] == nil then
      state.motifs[fileKey] = nil
      forgot = true
    else
      known[tostring(motif.id)] = true
    end
  end
  if forgot then save() end

  -- A record Workflow already holds for this externalId, not yet in state.
  local function adopt_item(jobKey)
    local held = remote.byExternal[jobKey]
    if held == nil then return nil end
    return held.id
  end
  local function adopt_motif(jobKey, fileKey)
    local held = remote.byExternal[jobKey]
    if held == nil or state.items[jobKey] == nil or held.id ~= state.items[jobKey].id then return nil end
    for _, id in ipairs(held.motifs[fileKey] or {}) do
      if not known[tostring(id)] then return id end
    end
    return nil
  end

  if order_part(state.fingerprint) ~= built.orderFingerprint then
    if production_started then
      -- The stored fingerprint is kept, so the change stays visible.
      note("order fields changed after production started; not sent")
      deferred = true
    else
      v1.order_update(state.id, built.order)
      state.fingerprint = built.orderFingerprint .. "/"
      wrote()
    end
  end

  -- Takes a sent motif out of use: deleted before production; once in
  -- production marked replaced and kept, retired (or only kept, with a log
  -- line, when no replaced status is configured).
  local handled = {}
  local function withdraw(fileKey, motif)
    local item = state.items[motif.item]
    local held = remote.motifs[tostring(motif.id)]
    state.motifs[fileKey] = nil
    if held == nil or item == nil then
      -- Already gone from Workflow.
      save()
      return
    end
    if not held.started then
      v1.motif_delete(state.id, item.id, motif.id)
      wrote()
      return
    end
    local kept = string.match(fileKey, "^[^@]*") .. "@" .. tostring(motif.id)
    handled[kept] = true
    local status = present((cfg.motifStatus or {}).replaced)
    if status ~= nil then
      v1.motif_status(state.id, item.id, motif.id, status)
      state.motifs[kept] = { id = motif.id, item = motif.item, fingerprint = motif.fingerprint, retired = true }
      wrote()
    else
      ctx.log.warn("durst push: order " .. result.order .. ": would mark motif " .. tostring(motif.id)
        .. " replaced (no motifStatus.replaced configured)", nil)
      state.motifs[kept] = { id = motif.id, item = motif.item, fingerprint = motif.fingerprint, retired = false }
      save()
    end
  end

  local wanted = {}
  for _, item in ipairs(built.items) do
    local sent = state.items[item.key]
    if sent == nil then
      local adopted = adopt_item(item.key)
      if adopted ~= nil then
        -- Its content is unknown: an empty fingerprint updates it unless started.
        sent = { id = adopted, fingerprint = "" }
        state.items[item.key] = sent
        save()
      else
        local answer = v1.item_create(state.id, item.body)
        state.items[item.key] = { id = returned_id(answer, "item " .. item.key), fingerprint = item.fingerprint }
        wrote()
        sent_item(item, result)
      end
    end
    if sent ~= nil and sent.fingerprint ~= item.fingerprint then
      if remote.items[tostring(sent.id)] then
        note("item " .. item.key .. " (Workflow item " .. tostring(sent.id) .. ") changed after production started; not sent")
      else
        v1.item_update(state.id, sent.id, item.body)
        sent.fingerprint = item.fingerprint
        wrote()
        sent_item(item, result)
      end
    end
    local itemId = state.items[item.key].id
    for _, motif in ipairs(item.motifs) do
      wanted[motif.key] = true
      local previous = state.motifs[motif.key]
      if previous ~= nil and (previous.fingerprint ~= motif.fingerprint or previous.item ~= item.key) then
        local live = remote.motifs[tostring(previous.id)]
        if live ~= nil and live.started and state.items[previous.item] ~= nil and present((cfg.motifStatus or {}).replaced) == nil then
          -- Creating the new motif would leave two live motifs for one file.
          note("motif " .. motif.key .. " (Workflow " .. tostring(previous.id) .. "): artwork changed after production "
            .. "started; set motifStatus.replaced or resolve in Workflow")
          -- `previous` stays, so nothing below creates the new motif.
          deferred = true
        else
          withdraw(motif.key, previous)
          previous = nil
        end
      end
      local adopted = nil
      if previous == nil then adopted = adopt_motif(item.key, motif.key) end
      if adopted ~= nil then
        known[tostring(adopted)] = true
        state.motifs[motif.key] = { id = adopted, item = item.key, fingerprint = motif.fingerprint, retired = false }
        save()
      elseif previous == nil then
        local answer = v1.motif_create(state.id, itemId, motif.body)
        state.motifs[motif.key] = {
          id = returned_id(answer, "motif " .. motif.key), item = item.key, fingerprint = motif.fingerprint, retired = false,
        }
        wrote()
      end
    end
  end

  -- Motifs whose file left the order.
  local gone = {}
  for fileKey, motif in pairs(state.motifs) do
    if not wanted[fileKey] and not handled[fileKey] and not motif.retired then gone[#gone + 1] = fileKey end
  end
  table.sort(gone)
  for _, fileKey in ipairs(gone) do withdraw(fileKey, state.motifs[fileKey]) end

  -- Items whose job left the order (or lost its artwork).
  local present_items = {}
  for _, item in ipairs(built.items) do present_items[item.key] = true end
  local leftover = {}
  for jobKey in pairs(state.items) do
    if not present_items[jobKey] then leftover[#leftover + 1] = jobKey end
  end
  table.sort(leftover)
  for _, jobKey in ipairs(leftover) do
    local item = state.items[jobKey]
    if remote.items[tostring(item.id)] then
      note("item " .. jobKey .. " (Workflow " .. tostring(item.id) .. ") no longer on the order; not removed")
    else
      v1.item_delete(state.id, item.id)
      state.items[jobKey] = nil
      wrote()
    end
  end

  if not deferred then state.fingerprint = built.fingerprint end
  save()
  if result.writes > 0 then result.action = "updated" else result.action = "unchanged" end
end

local function cancel_order(key, state, built, cfg, result)
  local remote = production(v1.order_get(state.id))
  local existing = remote.comment or ""
  -- A rerun after a failure part-way does not note the cancellation twice.
  if string.sub(existing, 1, #CANCEL_NOTE) ~= CANCEL_NOTE then
    local body = copy_fields(built.order)
    body.comment = string.trim(CANCEL_NOTE .. " " .. existing)
    v1.order_update(state.id, body)
    result.writes = result.writes + 1
    sync.put_state(key, state, M.ORDER_SCHEMA)
  end
  local status = present((cfg.motifStatus or {}).cancelled)
  local keys = {}
  for fileKey in pairs(state.motifs or {}) do keys[#keys + 1] = fileKey end
  table.sort(keys)
  for _, fileKey in ipairs(keys) do
    local motif = state.motifs[fileKey]
    local held = remote.motifs[tostring(motif.id)]
    local item = (state.items or {})[motif.item]
    if not motif.retired and held ~= nil and not held.started and item ~= nil then
      if status ~= nil then
        v1.motif_status(state.id, item.id, motif.id, status)
        result.writes = result.writes + 1
      else
        ctx.log.warn("durst push: order " .. result.order .. ": would mark motif " .. tostring(motif.id)
          .. " cancelled (no motifStatus.cancelled configured)", nil)
      end
    end
  end
  state.cancelled = true
  sync.put_state(key, state, M.ORDER_SCHEMA)
  result.action = "cancelled"
end

-- Pushes one order tree (source.ORDER_SELECTION). `cfg` is mapping.config's
-- result; options.dryRun builds and validates without writing anything.
-- Returns { order, action, writes, skipped, notSent, validation? }.
function M.order(tree, cfg, options)
  options = options or {}
  local dry = options.dryRun == true
  local result = { order = tostring(tree.id), action = "skipped", writes = 0, skipped = {}, notSent = {} }
  local key = "order:" .. tostring(tree.id)
  local state = sync.get_state(key, M.ORDER_SCHEMA)
  local sent = state.id ~= nil
  local cancelled = tree.status == "CANCELLED"

  -- An order is sent once confirmed or later; a draft is left alone.
  if tree.status == "DRAFT" then return result end
  if not sent and (cancelled or #jobs_of(tree) == 0) then return result end

  if sent and cancelled then
    if state.cancelled then
      result.action = "unchanged"
      return result
    end
    local customer = present(tree.customer)
    local customerState = {}
    if type(customer) == "table" and present(customer.id) ~= nil then
      customerState = sync.get_state("customer:" .. tostring(customer.id), M.CUSTOMER_SCHEMA)
    end
    local built = build(tree, cfg, customerState, result)
    if dry then
      result.action = "cancelled"
      return result
    end
    cancel_order(key, state, built, cfg, result)
    return result
  end

  -- A customer a state rebuild could not match is not created: it may be in
  -- Workflow already, and a second one would be a duplicate.
  local owner = present(tree.customer)
  if type(owner) == "table" and present(owner.id) ~= nil then
    local known = sync.get_state("customer:" .. tostring(owner.id), M.CUSTOMER_SCHEMA)
    local recovery = sync.get_state(M.RECOVERY_KEY, M.RECOVERY_SCHEMA)
    if known.id == nil and (recovery.blocked or {})[tostring(owner.id)] == true then
      result.notSent[#result.notSent + 1] = "customer " .. tostring(owner.id)
        .. " is blocked until it is matched in Workflow; run rebuild_state or resolve it before this order is sent"
      return result
    end
  end

  local customerState, newCompany, interrupted = push_customer(tree.customer, result, dry)
  if interrupted then
    not_sent(result, "customer " .. tostring(owner.id) .. ": an earlier company create was interrupted and may have "
      .. "reached Workflow; it is blocked, run rebuild_state before this order is sent")
    return result
  end
  local built = build(tree, cfg, customerState, result)

  if dry then
    result.validation = {}
    local function collect(answer)
      for _, failure in ipairs(answer.failures or {}) do result.validation[#result.validation + 1] = tostring(failure) end
    end
    if newCompany ~= nil then collect(v1.validate("company", newCompany)) end
    collect(v1.validate("order", create_body(built)))
    if not sent then
      result.action = "created"
    elseif state.fingerprint == built.fingerprint then
      result.action = "unchanged"
    else
      result.action = "updated"
    end
    return result
  end

  if not sent then
    local orderId = tostring(tree.id)
    if pending("order", orderId) then
      -- An earlier create may have reached Workflow: adopt what is there.
      local found = find_order(orderId)
      if found ~= nil then
        state = { id = found, fingerprint = "/", cancelled = false }
        sync.put_state(key, state, M.ORDER_SCHEMA)
        clear_pending("order", orderId)
        ctx.log.info("durst push: order " .. orderId .. ": adopted Workflow print order " .. tostring(found)
          .. " from an interrupted create", nil)
        update_order(key, state, built, cfg, result)
        return result
      end
    end
    create_order(key, orderId, built, result)
  elseif state.fingerprint == built.fingerprint then
    result.action = "unchanged"
  else
    update_order(key, state, built, cfg, result)
  end
  return result
end

return M
