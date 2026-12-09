local t = require("test")
local subject = require("cococo.subject")

local function fixture(options)
  options = options or {}
  local calls = { runs = {}, requests = {}, jobs = {} }
  local libraries = {
    orders = {
      STATE_KEY = "push", STATE_SCHEMA = "push_state",
      run = function(input, config) calls.runs[#calls.runs + 1] = { input = input, config = config } return { done = 0 } end,
      run_one = function(input, dry) calls.one = { input = input, dry = dry } return { action = "created" } end,
      resolve = function(value) return (options.numbers or {})[value] or value end,
    },
    sync = {
      get_state = function(key, schema)
        calls.state = { key = key, schema = schema }
        if key == "push" then return { cursor = "c9", cycle = 2 } end
        if key == "substrates" then return { links = { ["1"] = {}, ["2"] = {} }, page = 3 } end
        return (options.sent or {})[key] or {}
      end,
    },
    push = { ORDER_SCHEMA = "order_sent" },
    substrates = { STATE_KEY = "substrates", STATE_SCHEMA = "substrate_links" },
    v1 = { create_production_jobs = function(id) calls.jobs[#calls.jobs + 1] = id return { { id = 1 } } end },
    http = {
      request = function(method, path, body, query)
        -- As http.check_path: the frontend API is a valid transport path.
        if not string.match(path, "^/api/v[12]/") and not string.match(path, "^/frontend%-api/") then
          error("durst http: path must be under /api/v1/, /api/v2/ or /frontend-api/")
        end
        calls.requests[#calls.requests + 1] = { method = method, path = path, query = query }
        return { status = 200, body = options.body, text = "" }
      end,
    },
  }
  t.mock.host("ctx.script.load"):using(function(name) return libraries[name] end)
  t.mock.host("ctx.log.info"):returns(nil)
  return calls
end

t.it("timer does nothing when scheduling is off", function()
  local calls = fixture()
  local handlers = subject.load()
  t.expect(handlers.timer("push_orders", { schedulePush = false })):is_nil()
  t.expect(handlers.timer("push_orders", {})):is_nil()
  t.expect(#calls.runs):eq(0)
  handlers.timer("push_orders", { schedulePush = true, startFrom = "2026-01-01" })
  t.expect(#calls.runs):eq(1)
  t.expect(calls.runs[1].config.startFrom):eq("2026-01-01")
end)

t.it("routes the Actions to the order sweep", function()
  local calls = fixture()
  local handlers = subject.load()
  handlers.command("preview_order", { order = "A1" })
  t.expect(calls.one.dry):eq(true)
  handlers.command("push_order", { order = "A1" })
  t.expect(calls.one.dry):eq(false)
  handlers.command("push_orders", { batch = 3 })
  t.expect(calls.runs[1].input.batch):eq(3)
end)

t.it("create_production_jobs refuses an order not yet sent", function()
  local calls = fixture({ numbers = { ["N-7"] = "id-7" }, sent = { ["order:id-8"] = { id = 55, fingerprint = "f" } } })
  local handlers = subject.load()
  local ok, err = pcall(handlers.command, "create_production_jobs", { order = "N-7" })
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "order N-7 has not been sent to Workflow", 1, true) ~= nil):eq(true)
  t.expect(#calls.jobs):eq(0)
  local result = handlers.command("create_production_jobs", { order = "id-8" })
  t.expect(calls.jobs[1]):eq(55)
  t.expect(result.workflowOrder):eq(55)
end)

t.it("dump_endpoint refuses anything but GET paths in the Workflow APIs", function()
  local calls = fixture({ body = { total = 50, items = (function()
    local list = {}
    for i = 1, 30 do list[i] = { id = i } end
    return list
  end)() } })
  local handlers = subject.load()
  local ok = pcall(handlers.command, "dump_endpoint", { path = "/api/v1/orders", method = "POST" })
  t.expect(ok):eq(false)
  ok = pcall(handlers.command, "dump_endpoint", { path = "/admin/secret" })
  t.expect(ok):eq(false)
  t.expect(#calls.requests):eq(0)
  local result = handlers.command("dump_endpoint", { path = "/api/v1/orders", query = { page = 1 } })
  t.expect(calls.requests[1].method):eq("GET")
  t.expect(#result.body.items):eq(20)
  t.expect(result.counts.items):eq(30)
end)

t.it("dump_endpoint refuses the frontend API before any request", function()
  local calls = fixture({ body = { id = 1 } })
  local handlers = subject.load()
  local ok, err = pcall(handlers.command, "dump_endpoint", { path = "/frontend-api/contact/1" })
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "/api/v1/ or /api/v2/", 1, true) ~= nil):eq(true)
  ok = pcall(handlers.command, "dump_endpoint", { path = "/api/v3/x" })
  t.expect(ok):eq(false)
  t.expect(#calls.requests):eq(0)
end)

t.it("sync_status returns the stored push state and substrate counts", function()
  fixture()
  local status = subject.load().command("sync_status", {})
  t.expect(status.push.cursor):eq("c9")
  t.expect(status.push.cycle):eq(2)
  t.expect(status.substrates.links):eq(2)
  t.expect(status.substrates.page):eq(3)
end)
