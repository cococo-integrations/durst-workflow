local t = require("test")
local subject = require("cococo.subject")

local function fixture(mode, result)
  local f = { mutations = 0, lines = {} }
  local function api(document, variables)
    if string.find(document, "query DurstInstances", 1, true) then
      local edges = { { node = { id = "igi_other", integrationId = "other" } } }
      if mode ~= "missing" then
        edges[#edges + 1] = { node = { id = "igi_found", name = "Durst", integrationId = "com.wearecococo.durst-workflow",
          status = mode == "paused" and "PAUSED" or "ACTIVE" } }
      end
      return { listIntegrationInstances = { edges = edges, pageInfo = { hasNextPage = false } } }
    end
    if string.find(document, "query DurstInstance", 1, true) then
      return { getIntegrationInstance = { id = variables.id, status = "ACTIVE",
        integrationId = mode == "wrong" and "other" or "com.wearecococo.durst-workflow" } }
    end
    f.mutations = f.mutations + 1
    f.last = variables.input
    if mode == "rejected" then return { runIntegrationAction = { errors = { { path = "_", message = "failed" } } } } end
    return { runIntegrationAction = { result = result or { ok = true }, errors = {} } }
  end
  f.commands = subject.load()(api, function(text) f.lines[#f.lines + 1] = text end)
  return f
end

t.it("runs an Action on the discovered instance", function()
  local f = fixture()
  f.commands.run("push_orders", '{"batch":5}')
  t.expect(f.last.instanceId):eq("igi_found")
  t.expect(f.last.name):eq("push_orders")
  t.expect(f.last.input.batch):eq(5)
  t.expect(json.decode(f.lines[1]).ok):eq(true)
end)

t.it("accepts an explicit instance ID before the Action", function()
  local f = fixture()
  f.commands.run("igi_explicit", "sync_status")
  t.expect(f.last.instanceId):eq("igi_explicit")
  t.expect(f.last.name):eq("sync_status")
end)

t.it("refuses a missing Action name and non-object input before any call", function()
  local f = fixture()
  t.expect(pcall(f.commands.run)):eq(false)
  t.expect(pcall(f.commands.run, "push_orders", "[1]")):eq(false)
  t.expect(f.mutations):eq(0)
end)

t.it("refuses a missing, paused or foreign instance", function()
  t.expect(pcall(fixture("missing").commands.substrates)):eq(false)
  t.expect(pcall(fixture("paused").commands.substrates)):eq(false)
  t.expect(pcall(fixture("wrong").commands.substrates, "igi_x")):eq(false)
end)

t.it("reports Action errors", function()
  t.expect(pcall(fixture("rejected").commands.substrates)):eq(false)
end)

t.it("sends a raw GET as dump_endpoint and refuses a path without a leading slash", function()
  local f = fixture()
  f.commands.get("/api/v1/printOrders", '{"pageSize":1}')
  t.expect(f.last.name):eq("dump_endpoint")
  t.expect(f.last.input.path):eq("/api/v1/printOrders")
  t.expect(f.last.input.query.pageSize):eq(1)
  t.expect(pcall(f.commands.get, "api/v1/x")):eq(false)
end)

t.it("runs substrates as sync_substrates", function()
  local f = fixture()
  f.commands.substrates()
  t.expect(f.last.name):eq("sync_substrates")
end)

t.it("push sends the order and prints failed entries that have no action", function()
  local f = fixture(nil, { done = true, wrapped = false, results = {
    { order = "o1", action = "created", writes = 3 },
    { order = "o2", error = "customer blocked" },
  } })
  f.commands.push("ORD-1")
  t.expect(f.last.name):eq("push_order")
  t.expect(f.last.input.order):eq("ORD-1")
  t.expect(f.lines[1]):eq("o1 created (3 writes)")
  t.expect(f.lines[2]):eq("o2 FAILED: customer blocked")
  t.expect(f.lines[3]):eq("done: true")
end)

t.it("preview prints a single result and its checks, and requires an order", function()
  local f = fixture(nil, { order = "o1", action = "created", writes = 0, checks = { "motif field X is mandatory" } })
  f.commands.preview("igi_a", "ORD-2")
  t.expect(f.last.instanceId):eq("igi_a")
  t.expect(f.last.name):eq("preview_order")
  t.expect(f.lines[1]):eq("o1 created (0 writes)")
  t.expect(f.lines[2]):eq("check: motif field X is mandatory")
  t.expect(pcall(f.commands.preview)):eq(false)
  t.expect(pcall(f.commands.push)):eq(false)
end)

t.it("prints each entry's validation failures, changes not sent and skipped files", function()
  local f = fixture(nil, { order = "o1", action = "created", writes = 0,
    validation = { "name is mandatory" },
    notSent = { "order fields changed after production started; not sent" },
    skipped = { { file = "f2", reason = "no path prefix matches /x/f2.pdf" } },
    checks = { "colorPolicyId not checked: no public endpoint" } })
  f.commands.preview("ORD-3")
  t.expect(f.lines[1]):eq("o1 created (0 writes)")
  t.expect(f.lines[2]):eq("  validation: name is mandatory")
  t.expect(f.lines[3]):eq("  not sent: order fields changed after production started; not sent")
  t.expect(f.lines[4]):eq("  skipped: f2: no path prefix matches /x/f2.pdf")
  t.expect(f.lines[5]):eq("check: colorPolicyId not checked: no public endpoint")
  t.expect(#f.lines):eq(5)
end)
