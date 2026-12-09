local t = require("test")
local subject = require("cococo.subject")

-- These tests run the real v1, http, mapping and sync libraries against a
-- small fake Workflow behind ctx.device.http; only substrates is stubbed.

local function reply(status, value)
  local text = ""
  if value ~= nil then text = json.encode(value) end
  return true, { status = status, headers = { ["content-type"] = "application/json" }, body = text }
end

local function copy(value)
  return json.decode(json.encode(value))
end

-- The store: a session token is already held, so no login happens.
local function store()
  local s = { data = { ["token_state/token"] = { token = "tok" } }, puts = 0 }
  t.mock.host("ctx.store.get"):using(function(key, schema)
    local value = s.data[tostring(schema) .. "/" .. key]
    if value == nil then return true, nil end
    return true, { data = copy(value) }
  end)
  t.mock.host("ctx.store.put"):using(function(key, value, schema)
    s.data[tostring(schema) .. "/" .. key] = copy(value)
    s.puts = s.puts + 1
    return true, ""
  end)
  t.mock.host("ctx.store.delete"):using(function(key, schema)
    s.data[tostring(schema) .. "/" .. key] = nil
    return true, ""
  end)
  return s
end

local function find_item(order, itemId)
  for _, item in ipairs(order.printOrderItems) do
    if item.id == itemId then return item end
  end
  return nil
end

-- A fake Workflow keeping one print order. `fail(call)` may refuse a call;
-- `refuse` is the failure every validation reports. `lose(call)` handles a
-- call and then loses the response (a timeout); `drop(call)` fails it on the
-- way there, so Workflow never sees it.
local function server()
  local s = { calls = {}, bodies = {}, ids = 100, order = nil, fail = nil, refuse = nil, lose = nil, drop = nil }
  local function next_id()
    s.ids = s.ids + 1
    return s.ids
  end
  local function motif_of(body)
    return { id = next_id(), externalId = body.externalId, status = "NEW", productionJobIds = {} }
  end
  local function item_of(body)
    local item = { id = next_id(), externalId = body.externalId, status = "NEW", motifs = {} }
    for _, motif in ipairs(body.motifs or {}) do item.motifs[#item.motifs + 1] = motif_of(motif) end
    return item
  end
  local handle
  t.mock.host("ctx.device.http"):using(function(device, request)
    local call = request.method .. " " .. request.path
    if s.drop ~= nil and s.drop(call) then
      s.calls[#s.calls + 1] = call
      return false, "timeout"
    end
    local ok, response = handle(device, request)
    if s.lose ~= nil and s.lose(call) then return false, "timeout" end
    return ok, response
  end)
  handle = function(device, request)
    local body = nil
    if request.body ~= nil and request.body ~= "" then body = json.decode(request.body) end
    local path = request.path
    local call = request.method .. " " .. path
    s.calls[#s.calls + 1] = call
    s.bodies[#s.calls] = body
    if s.fail ~= nil and s.fail(call) then return reply(400, { validationFailures = { "refused" } }) end
    if string.match(path, "/validate$") then
      if s.refuse ~= nil then return reply(400, { ok = false, validationFailures = { s.refuse } }) end
      return reply(200, { ok = true })
    end
    if string.match(path, "^/api/v1/customers/companies/") then
      local out = { id = 500, contacts = {}, addresses = {} }
      for i, contact in ipairs(body.contacts) do out.contacts[i] = { id = 600 + i, externalId = contact.externalId } end
      for i in ipairs(body.addresses) do out.addresses[i] = { id = 700 + i } end
      return reply(200, out)
    end
    if call == "POST /api/v1/printOrders/create" then
      s.order = { id = next_id(), externalId = body.externalId, comment = body.comment, status = "NEW", printOrderItems = {} }
      for _, item in ipairs(body.printOrderItems or {}) do
        s.order.printOrderItems[#s.order.printOrderItems + 1] = item_of(item)
      end
      return reply(200, s.order)
    end
    if call == "GET /api/v1/printOrders" then return reply(200, { s.order }) end
    if request.method == "GET" then return reply(200, s.order) end
    local itemId = tonumber(string.match(path, "/printOrderItems/(%d+)"))
    local motifId = tonumber(string.match(path, "/motifs/(%d+)$"))
    if string.match(path, "/printOrderItems/create$") then
      local item = item_of(body)
      s.order.printOrderItems[#s.order.printOrderItems + 1] = item
      return reply(200, item)
    end
    if string.match(path, "/motifs/create$") then
      local motif = motif_of(body)
      local item = find_item(s.order, itemId)
      item.motifs[#item.motifs + 1] = motif
      return reply(200, motif)
    end
    if motifId ~= nil then
      local item = find_item(s.order, itemId)
      for index, motif in ipairs(item.motifs) do
        if motif.id == motifId then
          if request.method == "DELETE" then
            table.remove(item.motifs, index)
            return reply(204, nil)
          end
          motif.status = body.status
          return reply(200, motif)
        end
      end
      return reply(404, nil)
    end
    if request.method == "DELETE" and itemId ~= nil then
      for index, item in ipairs(s.order.printOrderItems) do
        if item.id == itemId then table.remove(s.order.printOrderItems, index) end
      end
      return reply(204, nil)
    end
    if request.method == "PUT" and itemId == nil then s.order.comment = body.comment end
    return reply(200, body)
  end
  return s
end

-- Gives every Workflow motif made for CoCoCo file `fileId` a production job.
local function start(s, fileId)
  for _, item in ipairs(s.order.printOrderItems) do
    for _, motif in ipairs(item.motifs) do
      if motif.externalId == fileId then motif.productionJobIds = { 9 } end
    end
  end
end

local function logs()
  local l = { warn = {}, info = {} }
  t.mock.host("ctx.log.warn"):using(function(message) l.warn[#l.warn + 1] = message end)
  t.mock.host("ctx.log.info"):using(function(message) l.info[#l.info + 1] = message end)
  return l
end

-- A plain assertion for conditions: each t.expect is a host object, and this
-- suite is near the test VM's object limit.
local function check(condition)
  if not condition then error("expected a true condition", 2) end
end

-- A plain clock: each time.now() would otherwise create a host object, and
-- the suite's many requests run out of the object limit.
local clock = { epoch_millis = function() return 0 end }
time = { now = function() return clock end }

local function setup(status)
  local libraries = {}
  t.mock.host("ctx.script.load"):using(function(name)
    if name == "substrates" then
      return { workflow_id = function(id) if id == "sub_1" then return 42 end return nil end }
    end
    if libraries[name] == nil then libraries[name] = require("lua.libraries." .. name) end
    return libraries[name]
  end)
  local mapping = require("lua.libraries.mapping")
  return {
    store = store(),
    server = server(),
    logs = logs(),
    push = subject.load(),
    cfg = mapping.config({
      pathPrefixes = { { from = "/art/", to = "/mnt/art/" } },
      motifStatus = status or { replaced = "REPLACED", cancelled = "VOID" },
    }),
  }
end

local function file(id, uri)
  return { id = id, externalUri = uri or ("/art/" .. id .. ".pdf"), usageRole = "ARTWORK", pageCount = 1 }
end

local function line(n, jobId, name, files, substrate)
  return {
    id = "ol_" .. n, lineNumber = n, jobId = jobId,
    job = {
      id = jobId, name = name, jobNumber = n,
      components = { { id = "cmp_" .. n, name = name, quantity = 100, desiredSubstrateId = substrate, artworkFiles = files } },
    },
  }
end

-- A two-job order: job_1 (substrate sub_1) and job_2, one artwork file each
-- unless told otherwise; false leaves that line out.
local function tree(files1, files2)
  local order = {
    id = "ord_1", orderNumber = "SO-1", status = "CONFIRMED", poReference = "PO 9",
    requiredDeliveryDate = "2026-12-20",
    customer = {
      id = "cus_1", name = "Ada Print",
      contacts = { { id = "con_1", firstName = "Ada", lastName = "Lovelace" } },
      addresses = { { id = "adr_1", street1 = "1 Mill Lane" }, { id = "adr_2", street1 = "2 Dock Road" } },
    },
    contact = { id = "con_1" }, billingAddress = { id = "adr_1" }, shippingAddress = { id = "adr_2" },
    orderLines = {},
  }
  if files1 ~= false then order.orderLines[#order.orderLines + 1] = line(1, "job_1", "Flyer", files1 or { file("f1") }, "sub_1") end
  if files2 ~= false then order.orderLines[#order.orderLines + 1] = line(2, "job_2", "Poster", files2 or { file("f2") }, nil) end
  return order
end

local function calls_since(s, from)
  local list = {}
  for i = from + 1, #s.calls do list[#list + 1] = s.calls[i] end
  return list
end

local function order_state(f)
  return f.store.data["order_sent/order:ord_1"]
end

t.it("creates customer, order, items and motifs in one order call", function()
  local f = setup()
  local result = f.push.order(tree(), f.cfg, {})
  t.expect(result.action):eq("created")
  t.expect(result.order):eq("ord_1")
  t.expect(result.writes):eq(2)
  t.expect(f.server.calls):deep_eq({ "POST /api/v1/customers/companies/create", "POST /api/v1/printOrders/create" })
  local sent = f.server.bodies[2]
  t.expect(sent.externalId):eq("ord_1")
  t.expect(sent.customerReference.id):eq(500)
  t.expect(sent.invoiceAddressReference.id):eq(701)
  t.expect(#sent.printOrderItems):eq(2)
  local first, second = sent.printOrderItems[1], sent.printOrderItems[2]
  t.expect(first.externalId):eq("job_1")
  t.expect(first.deliveryContactReference.id):eq(601)
  t.expect(first.deliveryAddressReference.id):eq(702)
  t.expect(first.deliveryDate):eq("2026-12-20")
  t.expect(first.substrateReference.id):eq(42)
  t.expect(second.substrateReference):is_nil()
  t.expect(first.motifs[1].externalId):eq("f1")
  t.expect(first.motifs[1].pdfFileLink.uri):eq("/mnt/art/f1.pdf")
  t.expect(second.motifs[1].externalId):eq("f2")
  local customer = f.store.data["customer_sent/customer:cus_1"]
  t.expect(customer.id):eq(500)
  t.expect(customer.contacts):deep_eq({ con_1 = 601 })
  t.expect(customer.addresses):deep_eq({ adr_1 = 701, adr_2 = 702 })
  local state = order_state(f)
  t.expect(state.id):eq(f.server.order.id)
  t.expect(state.cancelled):eq(false)
  t.expect(state.items.job_1.id):eq(f.server.order.printOrderItems[1].id)
  t.expect(state.items.job_2.id):eq(f.server.order.printOrderItems[2].id)
  t.expect(state.motifs.f1.id):eq(f.server.order.printOrderItems[1].motifs[1].id)
  t.expect(state.motifs.f1.item):eq("job_1")
  t.expect(state.motifs.f2.item):eq("job_2")
  t.expect(state.motifs.f2.retired):eq(false)
end)

t.it("sends nothing for an unchanged order", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  local before = #f.server.calls
  local result = f.push.order(tree(), f.cfg, {})
  t.expect(result.action):eq("unchanged")
  t.expect(result.writes):eq(0)
  t.expect(#f.server.calls):eq(before)
end)

t.it("updates an item that changed before production started", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  local before = #f.server.calls
  local changed = tree()
  changed.orderLines[1].job.name = "Flyer v2"
  local result = f.push.order(changed, f.cfg, {})
  local itemId = order_state(f).items.job_1.id
  t.expect(result.action):eq("updated")
  t.expect(result.writes):eq(1)
  t.expect(calls_since(f.server, before)):deep_eq({
    "GET /api/v1/printOrders/" .. f.server.order.id,
    "PUT /api/v1/printOrders/" .. f.server.order.id .. "/printOrderItems/" .. itemId,
  })
  t.expect(f.server.bodies[#f.server.calls].name):eq("Flyer v2")
  t.expect(f.server.bodies[#f.server.calls].motifs):is_nil()
  t.expect(#result.notSent):eq(0)
end)

t.it("does not update an item already in production and reports it", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  start(f.server, "f1")
  local before = #f.server.calls
  local changed = tree()
  changed.orderLines[1].job.name = "Flyer v2"
  local result = f.push.order(changed, f.cfg, {})
  t.expect(calls_since(f.server, before)):deep_eq({ "GET /api/v1/printOrders/" .. f.server.order.id })
  t.expect(result.writes):eq(0)
  t.expect(#result.notSent):eq(1)
  check(string.find(result.notSent[1], "job_1", 1, true) ~= nil)
  -- Reported once: the order is now recorded as seen.
  local again = f.push.order(changed, f.cfg, {})
  t.expect(again.action):eq("unchanged")
end)

t.it("replaces a changed motif by delete and create before production", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  local old = order_state(f).motifs.f1.id
  local itemId = order_state(f).items.job_1.id
  local orderId = f.server.order.id
  local before = #f.server.calls
  local result = f.push.order(tree({ file("f1", "/art/f1-v2.pdf") }), f.cfg, {})
  t.expect(calls_since(f.server, before)):deep_eq({
    "GET /api/v1/printOrders/" .. orderId,
    "DELETE /api/v1/printOrders/" .. orderId .. "/printOrderItems/" .. itemId .. "/motifs/" .. old,
    "POST /api/v1/printOrders/" .. orderId .. "/printOrderItems/" .. itemId .. "/motifs/create",
  })
  t.expect(result.writes):eq(2)
  local state = order_state(f)
  check(state.motifs.f1.id ~= old)
  t.expect(state.motifs.f1.retired):eq(false)
  t.expect(f.server.bodies[#f.server.calls].pdfFileLink.uri):eq("/mnt/art/f1-v2.pdf")
end)

t.it("marks a changed motif in production replaced and adds the new one", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  start(f.server, "f1")
  local old = order_state(f).motifs.f1.id
  local itemId = order_state(f).items.job_1.id
  local orderId = f.server.order.id
  local before = #f.server.calls
  local result = f.push.order(tree({ file("f1", "/art/f1-v2.pdf") }), f.cfg, {})
  local base = "/api/v1/printOrders/" .. orderId .. "/printOrderItems/" .. itemId .. "/motifs/"
  t.expect(calls_since(f.server, before)):deep_eq({
    "GET /api/v1/printOrders/" .. orderId,
    "PATCH " .. base .. old,
    "POST " .. base .. "create",
  })
  t.expect(f.server.bodies[before + 2]):deep_eq({ status = "REPLACED" })
  t.expect(result.writes):eq(2)
  local state = order_state(f)
  check(state.motifs.f1.id ~= old)
  local retired = state.motifs["f1@" .. tostring(old)]
  t.expect(retired.id):eq(old)
  t.expect(retired.item):eq("job_1")
  check(retired.retired)
  -- The retired motif is not touched again.
  local later = tree({ file("f1", "/art/f1-v2.pdf") })
  later.orderLines[2].job.name = "Poster v2"
  before = #f.server.calls
  f.push.order(later, f.cfg, {})
  t.expect(#calls_since(f.server, before)):eq(2)
end)

t.it("holds a changed motif in production when no replaced status is configured", function()
  local f = setup({})
  f.push.order(tree(), f.cfg, {})
  start(f.server, "f1")
  local old = order_state(f).motifs.f1.id
  local before = #f.server.calls
  local changed = tree({ file("f1", "/art/f1-v2.pdf") })
  local result = f.push.order(changed, f.cfg, {})
  -- Neither marked nor doubled: only the read.
  t.expect(calls_since(f.server, before)):deep_eq({ "GET /api/v1/printOrders/" .. f.server.order.id })
  t.expect(result.writes):eq(0)
  t.expect(result.notSent):deep_eq({
    "motif f1 (Workflow " .. tostring(old) .. "): artwork changed after production started; "
      .. "set motifStatus.replaced or resolve in Workflow",
  })
  local state = order_state(f)
  t.expect(state.motifs.f1.id):eq(old)
  t.expect(state.motifs["f1@" .. tostring(old)]):is_nil()
  -- Still pending: the next run reports it again rather than "unchanged".
  local again = f.push.order(changed, f.cfg, {})
  t.expect(#again.notSent):eq(1)
  -- Once a replaced status is configured, it goes through.
  local mapping = require("lua.libraries.mapping")
  local cfg = mapping.config({ pathPrefixes = { { from = "/art/", to = "/mnt/art/" } }, motifStatus = { replaced = "REPLACED" } })
  before = #f.server.calls
  local done = f.push.order(changed, cfg, {})
  local calls = calls_since(f.server, before)
  t.expect(#calls):eq(3)
  check(string.match(calls[2], "^PATCH ") ~= nil)
  check(string.match(calls[3], "^POST .*/motifs/create$") ~= nil)
  t.expect(#done.notSent):eq(0)
  check(order_state(f).motifs["f1@" .. tostring(old)].retired)
  t.expect(f.push.order(changed, cfg, {}).action):eq("unchanged")
end)

t.it("marks a cancelled order and its unstarted motifs", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  start(f.server, "f2")
  local state = order_state(f)
  local orderId = f.server.order.id
  local before = #f.server.calls
  local cancelled = tree()
  cancelled.status = "CANCELLED"
  local result = f.push.order(cancelled, f.cfg, {})
  t.expect(result.action):eq("cancelled")
  t.expect(calls_since(f.server, before)):deep_eq({
    "GET /api/v1/printOrders/" .. orderId,
    "PUT /api/v1/printOrders/" .. orderId,
    "PATCH /api/v1/printOrders/" .. orderId .. "/printOrderItems/" .. state.items.job_1.id .. "/motifs/" .. state.motifs.f1.id,
  })
  t.expect(f.server.bodies[before + 2].comment):eq("CANCELLED in CoCoCo. PO 9")
  t.expect(f.server.bodies[before + 3]):deep_eq({ status = "VOID" })
  check(order_state(f).cancelled)
  before = #f.server.calls
  local again = f.push.order(cancelled, f.cfg, {})
  t.expect(again.action):eq("unchanged")
  t.expect(#f.server.calls):eq(before)
end)

t.it("skips an order with no artwork", function()
  local f = setup()
  local proof = file("f1")
  proof.usageRole = "PROOF"
  local result = f.push.order(tree({ proof }, false), f.cfg, {})
  t.expect(result.action):eq("skipped")
  t.expect(result.writes):eq(0)
  t.expect(#f.server.calls):eq(0)
  t.expect(f.store.puts):eq(0)
  local cancelled = tree()
  cancelled.status = "CANCELLED"
  t.expect(f.push.order(cancelled, f.cfg, {}).action):eq("skipped")
  t.expect(#f.server.calls):eq(0)
end)

t.it("pushes the rest of an order when one motif is skipped", function()
  local f = setup()
  local result = f.push.order(tree(nil, { file("f2", "/elsewhere/f2.pdf") }), f.cfg, {})
  t.expect(result.action):eq("created")
  t.expect(#result.skipped):eq(1)
  t.expect(result.skipped[1].file):eq("f2")
  t.expect(result.skipped[1].reason):eq("no path prefix matches /elsewhere/f2.pdf")
  local sent = f.server.bodies[2]
  t.expect(#sent.printOrderItems):eq(2)
  t.expect(#sent.printOrderItems[1].motifs):eq(1)
  t.expect(sent.printOrderItems[2].motifs):is_nil()
  t.expect(order_state(f).motifs.f2):is_nil()
end)

t.it("keeps what was created when a later write fails", function()
  local f = setup()
  f.push.order(tree(nil, false), f.cfg, {})
  local creates = 0
  f.server.fail = function(call)
    if string.match(call, "/motifs/create$") then
      creates = creates + 1
      return creates == 3
    end
    return false
  end
  local full = tree(nil, { file("f2"), file("f3"), file("f4") })
  local ok = pcall(f.push.order, full, f.cfg, {})
  t.expect(ok):eq(false)
  local state = order_state(f)
  t.expect(state.id):eq(f.server.order.id)
  check(state.items.job_2 ~= nil)
  check(state.motifs.f2 ~= nil)
  check(state.motifs.f3 ~= nil)
  t.expect(state.motifs.f4):is_nil()
  f.server.fail = nil
  local before = #f.server.calls
  local result = f.push.order(full, f.cfg, {})
  local calls = calls_since(f.server, before)
  t.expect(#calls):eq(2)
  check(string.match(calls[1], "^GET ") ~= nil)
  check(string.match(calls[2], "^POST .*/motifs/create$") ~= nil)
  t.expect(f.server.bodies[#f.server.calls].externalId):eq("f4")
  t.expect(result.writes):eq(1)
  check(order_state(f).motifs.f4 ~= nil)
  t.expect(f.push.order(full, f.cfg, {}).action):eq("unchanged")
end)

t.it("dry run validates and writes nothing", function()
  local f = setup()
  f.server.refuse = "name is mandatory"
  local result = f.push.order(tree(), f.cfg, { dryRun = true })
  t.expect(f.server.calls):deep_eq({ "POST /api/v1/customers/companies/validate", "POST /api/v1/printOrders/validate" })
  t.expect(result.writes):eq(0)
  t.expect(result.validation):deep_eq({ "name is mandatory", "name is mandatory" })
  t.expect(f.store.puts):eq(0)
  t.expect(f.server.bodies[2].printOrderItems[1].motifs[1].externalId):eq("f1")
end)

t.it("skips a draft order", function()
  local f = setup()
  local draft = tree()
  draft.status = "DRAFT"
  local result = f.push.order(draft, f.cfg, {})
  t.expect(result.action):eq("skipped")
  t.expect(#f.server.calls):eq(0)
  t.expect(f.store.puts):eq(0)
end)

t.it("deletes an unstarted item whose job left the order", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  local state = order_state(f)
  local orderId = f.server.order.id
  local base = "/api/v1/printOrders/" .. orderId .. "/printOrderItems/" .. state.items.job_2.id
  local before = #f.server.calls
  local result = f.push.order(tree(nil, false), f.cfg, {})
  t.expect(calls_since(f.server, before)):deep_eq({
    "GET /api/v1/printOrders/" .. orderId,
    "DELETE " .. base .. "/motifs/" .. state.motifs.f2.id,
    "DELETE " .. base,
  })
  t.expect(result.writes):eq(2)
  t.expect(order_state(f).items.job_2):is_nil()
  t.expect(order_state(f).motifs.f2):is_nil()
  t.expect(f.push.order(tree(nil, false), f.cfg, {}).action):eq("unchanged")
end)

t.it("reports a started item whose job left the order", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  start(f.server, "f2")
  local itemId = order_state(f).items.job_2.id
  local before = #f.server.calls
  local result = f.push.order(tree(nil, false), f.cfg, {})
  local calls = calls_since(f.server, before)
  t.expect(#calls):eq(2)
  check(string.match(calls[2], "^PATCH ") ~= nil)
  t.expect(result.notSent):deep_eq({ "item job_2 (Workflow " .. tostring(itemId) .. ") no longer on the order; not removed" })
  t.expect(order_state(f).items.job_2.id):eq(itemId)
  local logged = false
  for _, message in ipairs(f.logs.info) do
    if string.find(message, "no longer on the order", 1, true) then logged = true end
  end
  check(logged)
end)

t.it("adopts a remote motif instead of creating a duplicate", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  local remoteId = order_state(f).motifs.f2.id
  f.store.data["order_sent/order:ord_1"].motifs.f2 = nil
  local changed = tree()
  changed.orderLines[2].job.name = "Poster v2"
  local before = #f.server.calls
  local result = f.push.order(changed, f.cfg, {})
  local calls = calls_since(f.server, before)
  t.expect(#calls):eq(2)
  check(string.match(calls[2], "^PUT .*/printOrderItems/%d+$") ~= nil)
  t.expect(result.writes):eq(1)
  t.expect(order_state(f).motifs.f2.id):eq(remoteId)
  t.expect(order_state(f).motifs.f2.item):eq("job_2")
end)

t.it("recreates an item deleted in Workflow", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  local oldId = order_state(f).items.job_2.id
  table.remove(f.server.order.printOrderItems, 2)
  local changed = tree()
  changed.orderLines[2].job.name = "Poster v2"
  local before = #f.server.calls
  f.push.order(changed, f.cfg, {})
  local calls = calls_since(f.server, before)
  t.expect(#calls):eq(3)
  check(string.match(calls[2], "^POST .*/printOrderItems/create$") ~= nil)
  check(string.match(calls[3], "^POST .*/motifs/create$") ~= nil)
  local state = order_state(f)
  check(state.items.job_2.id ~= oldId)
  t.expect(state.motifs.f2.item):eq("job_2")
  t.expect(f.server.order.printOrderItems[2].id):eq(state.items.job_2.id)
end)

t.it("refuses to create a customer rebuild could not resolve", function()
  local f = setup()
  f.store.data["recovery_state/recovery"] = { blocked = { cus_1 = true } }
  local result = f.push.order(tree(), f.cfg, {})
  t.expect(result.action):eq("skipped")
  t.expect(result.writes):eq(0)
  t.expect(#result.notSent):eq(1)
  check(string.find(result.notSent[1], "rebuild", 1, true) ~= nil)
  t.expect(#f.server.calls):eq(0)
  local dry = f.push.order(tree(), f.cfg, { dryRun = true })
  t.expect(dry.action):eq("skipped")
  t.expect(#f.server.calls):eq(0)
end)

t.it("updates, not creates, an order whose state was rebuilt with empty fingerprints", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  local order = f.server.order
  local state = order_state(f)
  local rebuilt = { id = order.id, fingerprint = "/", cancelled = false, items = {} }
  for jobKey, item in pairs(state.items) do rebuilt.items[jobKey] = { id = item.id, fingerprint = "" } end
  f.store.data["order_sent/order:ord_1"] = rebuilt
  f.store.data["customer_sent/customer:cus_1"] = {
    id = 500, fingerprint = "", contacts = { con_1 = 601 }, addresses = { adr_1 = 701, adr_2 = 702 },
  }
  local before = #f.server.calls
  local result = f.push.order(tree(), f.cfg, {})
  t.expect(result.action):eq("updated")
  local companyBody = nil
  for i = before + 1, #f.server.calls do
    local call = f.server.calls[i]
    check(call ~= "POST /api/v1/printOrders/create")
    t.expect(string.find(call, "/create", 1, true)):is_nil()
    check(string.match(call, "^DELETE") == nil)
    check(string.match(call, "^PATCH") == nil)
    if call == "PUT /api/v1/customers/companies/500" then companyBody = f.server.bodies[i] end
  end
  t.expect(companyBody.addresses[1].id):eq(701)
  t.expect(companyBody.addresses[2].id):eq(702)
  t.expect(companyBody.contacts[1].id):eq(601)
  local after = order_state(f)
  t.expect(after.motifs.f1.id):eq(order.printOrderItems[1].motifs[1].id)
  t.expect(after.motifs.f2.id):eq(order.printOrderItems[2].motifs[1].id)
  check(after.fingerprint ~= "/")
end)

t.it("does not push order fields once production has started", function()
  local f = setup()
  f.push.order(tree(), f.cfg, {})
  start(f.server, "f1")
  local stored = order_state(f).fingerprint
  local changed = tree()
  changed.poReference = "PO 10"
  local before = #f.server.calls
  local result = f.push.order(changed, f.cfg, {})
  t.expect(calls_since(f.server, before)):deep_eq({ "GET /api/v1/printOrders/" .. f.server.order.id })
  t.expect(result.notSent):deep_eq({ "order fields changed after production started; not sent" })
  t.expect(order_state(f).fingerprint):eq(stored)
  -- Still detectable on the next run.
  t.expect(f.push.order(changed, f.cfg, {}).notSent):deep_eq({ "order fields changed after production started; not sent" })
end)

t.it("adopts the order after a create whose response was lost", function()
  local f = setup()
  f.server.lose = function(call) return call == "POST /api/v1/printOrders/create" end
  local ok = pcall(f.push.order, tree(), f.cfg, {})
  t.expect(ok):eq(false)
  t.expect(order_state(f)):is_nil()
  t.expect(f.store.data["create_pending/pending:order:ord_1"].kind):eq("order")
  f.server.lose = nil
  local before = #f.server.calls
  local result = f.push.order(tree(), f.cfg, {})
  for _, call in ipairs(calls_since(f.server, before)) do
    check(call ~= "POST /api/v1/printOrders/create")
    t.expect(string.find(call, "/create", 1, true)):is_nil()
  end
  t.expect(calls_since(f.server, before)[1]):eq("GET /api/v1/printOrders")
  local state = order_state(f)
  t.expect(state.id):eq(f.server.order.id)
  t.expect(state.items.job_1.id):eq(f.server.order.printOrderItems[1].id)
  t.expect(state.motifs.f1.id):eq(f.server.order.printOrderItems[1].motifs[1].id)
  t.expect(f.store.data["create_pending/pending:order:ord_1"]):is_nil()
  t.expect(result.action):eq("updated")
  t.expect(f.push.order(tree(), f.cfg, {}).action):eq("unchanged")
end)

t.it("creates the order when an interrupted create never reached Workflow", function()
  local f = setup()
  f.server.drop = function(call) return call == "POST /api/v1/printOrders/create" end
  t.expect(pcall(f.push.order, tree(), f.cfg, {})):eq(false)
  f.server.drop = nil
  local before = #f.server.calls
  local result = f.push.order(tree(), f.cfg, {})
  t.expect(calls_since(f.server, before)):deep_eq({ "GET /api/v1/printOrders", "POST /api/v1/printOrders/create" })
  t.expect(result.action):eq("created")
  t.expect(f.store.data["create_pending/pending:order:ord_1"]):is_nil()
end)

t.it("clears the marker when Workflow rejects the create", function()
  local f = setup()
  f.server.fail = function(call) return call == "POST /api/v1/printOrders/create" end
  t.expect(pcall(f.push.order, tree(), f.cfg, {})):eq(false)
  t.expect(f.store.data["create_pending/pending:order:ord_1"]):is_nil()
  f.server.fail = nil
  local before = #f.server.calls
  f.push.order(tree(), f.cfg, {})
  t.expect(calls_since(f.server, before)):deep_eq({ "POST /api/v1/printOrders/create" })
end)

t.it("blocks the customer instead of creating it again after a lost company create", function()
  local f = setup()
  f.server.lose = function(call) return call == "POST /api/v1/customers/companies/create" end
  t.expect(pcall(f.push.order, tree(), f.cfg, {})):eq(false)
  t.expect(f.store.data["create_pending/pending:customer:cus_1"].kind):eq("customer")
  f.server.lose = nil
  local before = #f.server.calls
  local result = f.push.order(tree(), f.cfg, {})
  t.expect(#calls_since(f.server, before)):eq(0)
  t.expect(result.action):eq("skipped")
  t.expect(#result.notSent):eq(1)
  check(string.find(result.notSent[1], "rebuild_state", 1, true) ~= nil)
  check(f.store.data["recovery_state/recovery"].blocked.cus_1)
  -- The marker stays, so a rebuild that finds no company may let it be created.
  t.expect(f.store.data["create_pending/pending:customer:cus_1"].kind):eq("customer")
  t.expect(#calls_since(f.server, before)):eq(0)
end)

t.it("reports an item sent without a linked substrate", function()
  local f = setup()
  local order = tree()
  order.orderLines[1].job.components[1].desiredSubstrateId = "sub_9"
  local result = f.push.order(order, f.cfg, {})
  t.expect(result.action):eq("created")
  t.expect(result.notSent):deep_eq({ "item job_1 sent without a Workflow substrate: CoCoCo substrate sub_9 is not linked (run sync_substrates)" })
  local logged = false
  for _, message in ipairs(f.logs.info) do
    if string.find(message, "sub_9", 1, true) then logged = true end
  end
  check(logged)
  -- Not repeated for an unchanged order.
  t.expect(#f.push.order(order, f.cfg, {}).notSent):eq(0)
end)
