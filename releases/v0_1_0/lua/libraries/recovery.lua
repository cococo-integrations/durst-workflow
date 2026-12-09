-- Rebuilds what has been sent after the module's state was lost, from what
-- Workflow holds, so the next push updates records instead of duplicating
-- them. Fingerprints are written empty ("/" for an order, "" below it) so
-- they never match and the next push compares and updates. Customers come
-- from the frontend contact list; only ids are kept. A customer it cannot
-- find is blocked (recovery_state, key recovery) and push will not create it.

local sync = ctx.script.load("sync")
local v1 = ctx.script.load("v1")
local source = ctx.script.load("source")
local frontend = ctx.script.load("frontend")
local push = ctx.script.load("push")

local M = {}

-- Orders read from CoCoCo per query, and customers looked up per frontend call.
M.BATCH = 100

local function present(value)
  if value == nil or json.isnull(value) then return nil end
  return value
end

-- Items only. Motifs are left out on purpose: push adopts a motif Workflow
-- holds by its externalId, which keeps it instead of replacing it.
local function order_state(remote)
  local state = { id = remote.id, fingerprint = "/", cancelled = false, items = {} }
  for _, item in ipairs(present(remote.printOrderItems) or {}) do
    local jobKey = present(item.externalId)
    if jobKey ~= nil and present(item.id) ~= nil then
      state.items[tostring(jobKey)] = { id = item.id, fingerprint = "" }
    end
  end
  return state
end

local function has_customer(cid)
  return sync.get_state("customer:" .. cid, push.CUSTOMER_SCHEMA).id ~= nil
end

local function has_pending(cid)
  return sync.get_state(push.pending_key("customer", cid), push.PENDING_SCHEMA).kind ~= nil
end

-- Returns { orders, customers, unresolved, pending, stopped? }. `unresolved`
-- lists customers that could not be matched (blocked) and Workflow orders
-- whose externalIds CoCoCo could not read; `pending` lists customers blocked
-- because the run budget ended before they were looked up. `stopped` is true
-- when the budget ended the run early: run again, what is rebuilt is skipped.
function M.run()
  local expired = sync.budget()
  local result = { orders = 0, customers = 0, unresolved = {}, pending = {} }
  local recovery = sync.get_state(push.RECOVERY_KEY, push.RECOVERY_SCHEMA)
  recovery.blocked = recovery.blocked or {}
  local changed = false

  -- Workflow orders with a CoCoCo externalId and no state yet.
  local candidates, remoteBy = {}, {}
  for _, remote in ipairs(v1.orders_all()) do
    if result.stopped == nil and expired() then result.stopped = true end
    local external = present(remote.externalId)
    if result.stopped == nil and external ~= nil and present(remote.id) ~= nil then
      external = tostring(external)
      if remoteBy[external] == nil and sync.get_state("order:" .. external, push.ORDER_SCHEMA).id == nil then
        candidates[#candidates + 1] = external
        remoteBy[external] = remote
      end
    end
  end

  -- Their customers' ids, a batch at a time; order state is written as each
  -- batch is read.
  local customers, collected = {}, {}
  for first = 1, #candidates, M.BATCH do
    if result.stopped or expired() then
      result.stopped = true
      break
    end
    local slice = {}
    for i = first, math.min(first + M.BATCH - 1, #candidates) do slice[#slice + 1] = candidates[i] end
    local read, trees = pcall(source.order_customers, slice)
    if not read then
      -- An externalId CoCoCo cannot read (another system's, say) fails its
      -- whole batch; the batch is listed and the rest goes on.
      ctx.log.warn("durst recovery: " .. tostring(#slice) .. " Workflow orders could not be read from CoCoCo; listed as unresolved", nil)
      for _, id in ipairs(slice) do result.unresolved[#result.unresolved + 1] = id end
    else
      for _, id in ipairs(slice) do
        local tree = trees[id]
        if tree ~= nil then
          sync.put_state("order:" .. id, order_state(remoteBy[id]), push.ORDER_SCHEMA)
          result.orders = result.orders + 1
          local customer = present(tree.customer)
          if type(customer) == "table" and present(customer.id) ~= nil and customers[tostring(customer.id)] == nil then
            customers[tostring(customer.id)] = customer
            collected[#collected + 1] = tostring(customer.id)
          end
        end
      end
    end
  end

  -- Customers to match: those of the rebuilt orders without state, then those
  -- blocked earlier (by a rebuild or an interrupted company create).
  local wanted = {}
  for _, cid in ipairs(collected) do
    if not has_customer(cid) then wanted[#wanted + 1] = cid end
  end
  local earlier = {}
  for cid, flag in pairs(recovery.blocked) do
    if flag == true and customers[cid] == nil and not has_customer(cid) then earlier[#earlier + 1] = cid end
  end
  table.sort(earlier)
  if result.stopped == nil and #earlier > 0 then
    local read, records = pcall(source.customers, earlier)
    for _, cid in ipairs(earlier) do
      local record = read and records[cid] or nil
      if record ~= nil then
        customers[cid] = record
        wanted[#wanted + 1] = cid
      else
        result.unresolved[#result.unresolved + 1] = cid
      end
    end
  end

  -- Each found by externalId in the frontend, then read as a company so its
  -- contacts and addresses are matched to Workflow's ids.
  local index = 1
  while index <= #wanted do
    if result.stopped or expired() then
      result.stopped = true
      break
    end
    local chunk = {}
    for i = index, math.min(index + M.BATCH - 1, #wanted) do chunk[#chunk + 1] = wanted[i] end
    local called, found = pcall(frontend.contacts_by_external_ids, chunk)
    if not called or type(found) ~= "table" then
      found = nil
      ctx.log.warn("durst recovery: the frontend contact lookup failed; customers stay blocked", nil)
    end
    for _, cid in ipairs(chunk) do
      if result.stopped == nil and index > 1 and expired() then result.stopped = true end
      if result.stopped then break end
      index = index + 1
      local company = found and found[cid] or nil
      local state = nil
      if company ~= nil and present(company.id) ~= nil then
        local read, body = pcall(v1.company_get, company.id)
        if read and type(body) == "table" then
          state = { fingerprint = "" }
          local remembered = pcall(push.remember_company, state, customers[cid], body)
          if not remembered then state = nil end
        end
      end
      local marked = has_pending(cid)
      if state ~= nil then
        sync.put_state("customer:" .. cid, state, push.CUSTOMER_SCHEMA)
        if marked then push.clear_pending("customer", cid) end
        if recovery.blocked[cid] ~= nil then changed = true end
        recovery.blocked[cid] = nil
        result.customers = result.customers + 1
      elseif found ~= nil and company == nil and marked then
        -- An interrupted create that Workflow never got: push may create it.
        push.clear_pending("customer", cid)
        if recovery.blocked[cid] ~= nil then changed = true end
        recovery.blocked[cid] = nil
      else
        recovery.blocked[cid] = true
        changed = true
        result.unresolved[#result.unresolved + 1] = cid
      end
    end
  end

  -- Customers the budget left unmatched: blocked until a later rebuild.
  for i = index, #wanted do
    local cid = wanted[i]
    if recovery.blocked[cid] ~= true then changed = true end
    recovery.blocked[cid] = true
    result.pending[#result.pending + 1] = cid
  end

  if changed then
    local any = false
    for _ in pairs(recovery.blocked) do any = true end
    if not any then recovery.blocked = nil end
    sync.put_state(push.RECOVERY_KEY, recovery, push.RECOVERY_SCHEMA)
  end

  ctx.log.info("durst recovery: " .. tostring(result.orders) .. " orders and " .. tostring(result.customers) .. " customers rebuilt, "
    .. tostring(#result.unresolved) .. " unresolved, " .. tostring(#result.pending) .. " pending"
    .. (result.stopped and " (stopped at the run budget)" or ""), nil)
  return result
end

return M
