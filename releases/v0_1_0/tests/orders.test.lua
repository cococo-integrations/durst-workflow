local t = require("test")
local subject = require("cococo.subject")

-- push.order and source.* are tested elsewhere; here they are stubs, so the
-- tests cover only the sweep: its cursor, cycle, budget and log line.
-- `pages` maps the cursor a page is read after ("" for the start) to
-- { ids, cursor, more }; a sweep_page of a smaller size reads the same list.
local function fixture(options)
  local calls = { pushed = {}, puts = {}, logs = {}, sweeps = {}, warns = {} }
  local stored = options.state or {}
  local sync = {
    timing = { calls = 4, ms = 30 },
    budget = function()
      local checks = 0
      return function()
        checks = checks + 1
        return options.stop_after ~= nil and checks > options.stop_after
      end
    end,
    batch_size = function(default, input)
      if type(input) == "table" and type(input.batch) == "number" then return input.batch end
      return default
    end,
    get_state = function() return stored end,
    put_state = function(key, state, schema)
      calls.puts[#calls.puts + 1] = { key = key, schema = schema, state = state }
      stored = state
    end,
  }
  local source = {
    sweep_page = function(after, size, startFrom)
      if options.page_error then error(options.page_error) end
      calls.sweeps[#calls.sweeps + 1] = { after = after, size = size, startFrom = startFrom }
      local page = options.pages[after or ""]
      if size < #page.ids then
        local ids = {}
        for i = 1, size do ids[i] = page.ids[i] end
        return { ids = ids, cursor = "after-" .. ids[size], more = true }
      end
      return page
    end,
    orders = function(ids)
      local trees = {}
      for _, id in ipairs(ids) do trees[id] = { id = id } end
      return trees
    end,
    order_number = function(number) return options.numbers and options.numbers[number] or nil end,
    order = function(id) return { id = id } end,
  }
  local push = {
    order = function(tree, cfg, opts)
      if (options.fails or {})[tree.id] then error(options.fails[tree.id]) end
      calls.pushed[#calls.pushed + 1] = { tree = tree, cfg = cfg, opts = opts }
      return { order = tree.id, action = (options.actions or {})[tree.id] or "created", skipped = options.skipped or {}, notSent = {} }
    end,
  }
  local mapping = { config = function(raw)
    local cfg = { raw = raw }
    for k, v in pairs(options.cfg or {}) do cfg[k] = v end
    return cfg
  end }
  local v1 = { custom_fields = function()
    calls.v1 = (calls.v1 or 0) + 1
    return options.fields or {}
  end }
  local v2 = { substrate_category_exists = function(id)
    calls.v2 = (calls.v2 or 0) + 1
    return options.category ~= false
  end }
  local http = { timing = { calls = 2, ms = 120 } }
  t.mock.host("ctx.script.load"):using(function(name)
    if name == "sync" then return sync end
    if name == "source" then return source end
    if name == "push" then return push end
    if name == "mapping" then return mapping end
    if name == "v1" then return v1 end
    if name == "v2" then return v2 end
    return http
  end)
  t.mock.host("ctx.config.get"):using(function(key, default) return true, default end)
  t.mock.host("ctx.log.warn"):using(function(message) calls.warns[#calls.warns + 1] = message end)
  t.mock.host("ctx.log.info"):using(function(message) calls.logs[#calls.logs + 1] = message end)
  return calls
end

local CONFIG = { startFrom = "2026-01-01", mapping = "" }

t.it("pushes a page and stores the cursor of the last finished order", function()
  local calls = fixture({ stop_after = 2, pages = { [""] = { ids = { "o1", "o2" }, cursor = "c2", more = true } },
    actions = { o2 = "unchanged" } })
  local result = subject.load().run(nil, CONFIG)
  t.expect(result.done):eq(2)
  t.expect(result.wrapped):eq(false)
  t.expect(result.cursor):eq("c2")
  t.expect(#calls.pushed):eq(2)
  t.expect(calls.sweeps[1].size):eq(25)
  t.expect(calls.sweeps[1].startFrom):eq("2026-01-01")
  t.expect(calls.puts[1].key):eq("push")
  t.expect(calls.puts[1].schema):eq("push_state")
  t.expect(calls.puts[1].state.cursor):eq("c2")
  t.expect(calls.puts[1].state.cycle):eq(0)
  t.expect(calls.logs[1]):eq("push orders · 2 orders (1 created, 0 updated, 0 skipped, 1 unchanged, 0 failed) · workflow 2 calls 120ms · cococo 4 calls 30ms")
end)

t.it("wraps to the start at the end of the list", function()
  local calls = fixture({ state = { cursor = "c2", cycle = 3 },
    pages = { c2 = { ids = { "o3" }, cursor = "c3", more = false } } })
  local result = subject.load().run(nil, CONFIG)
  t.expect(result.wrapped):eq(true)
  t.expect(result.cursor):eq(nil)
  t.expect(calls.sweeps[1].after):eq("c2")
  t.expect(calls.puts[1].state.cursor):eq(nil)
  t.expect(calls.puts[1].state.cycle):eq(4)
end)

t.it("stops at the budget and resumes after the last finished order", function()
  local calls = fixture({ stop_after = 2,
    pages = { [""] = { ids = { "o1", "o2", "o3" }, cursor = "c3", more = true } } })
  local result = subject.load().run(nil, CONFIG)
  t.expect(result.done):eq(2)
  t.expect(result.wrapped):eq(false)
  t.expect(#calls.pushed):eq(2)
  -- The cursor after the second order, found by reading a page of two.
  t.expect(calls.sweeps[2].size):eq(2)
  t.expect(result.cursor):eq("after-o2")
  t.expect(calls.puts[1].state.cursor):eq("after-o2")
  t.expect(calls.puts[1].state.cycle):eq(0)
end)

t.it("reads page after page while the budget lasts", function()
  local calls = fixture({ pages = {
    [""] = { ids = { "o1", "o2" }, cursor = "c2", more = true },
    c2 = { ids = { "o3" }, cursor = "c3", more = false },
  } })
  local result = subject.load().run({ batch = 2 }, CONFIG)
  t.expect(result.done):eq(3)
  t.expect(result.wrapped):eq(true)
  t.expect(#calls.sweeps):eq(2)
  t.expect(calls.sweeps[1].size):eq(2)
  t.expect(calls.sweeps[2].after):eq("c2")
  t.expect(#calls.puts):eq(2)
  t.expect(calls.puts[1].state.cursor):eq("c2")
  t.expect(calls.puts[2].state.cursor):eq(nil)
  t.expect(calls.puts[2].state.cycle):eq(1)
  t.expect(#calls.logs):eq(1)
  t.expect(string.find(calls.logs[1], "3 orders (3 created", 1, true) ~= nil):eq(true)
end)

t.it("stops between pages when the budget is spent", function()
  local calls = fixture({ stop_after = 2, pages = {
    [""] = { ids = { "o1", "o2" }, cursor = "c2", more = true },
    c2 = { ids = { "o3" }, cursor = "c3", more = false },
  } })
  local result = subject.load().run(nil, CONFIG)
  t.expect(result.done):eq(2)
  t.expect(#calls.sweeps):eq(1)
  t.expect(result.cursor):eq("c2")
  t.expect(#calls.puts):eq(1)
end)

t.it("push_order accepts an order number", function()
  local calls = fixture({ numbers = { ["ORD-9"] = "id-9" }, pages = {} })
  local result = subject.load().run_one({ order = "ORD-9" }, false)
  t.expect(calls.pushed[1].tree.id):eq("id-9")
  t.expect(calls.pushed[1].opts.dryRun):eq(false)
  t.expect(result.action):eq("created")
  subject.load().run_one({ order = "id-1" }, true)
  t.expect(calls.pushed[2].tree.id):eq("id-1")
  t.expect(calls.pushed[2].opts.dryRun):eq(true)
end)

t.it("carries on past an order that fails", function()
  local long = string.rep("x", 400)
  local calls = fixture({ stop_after = 3, fails = { o2 = long },
    pages = { [""] = { ids = { "o1", "o2", "o3" }, cursor = "c3", more = true } } })
  local result = subject.load().run(nil, CONFIG)
  t.expect(result.done):eq(3)
  t.expect(#calls.pushed):eq(2)
  t.expect(result.results[2].order):eq("o2")
  t.expect(#result.results[2].error <= 300):eq(true)
  t.expect(result.cursor):eq("c3")
  t.expect(calls.puts[1].state.cursor):eq("c3")
  t.expect(#calls.warns):eq(1)
  t.expect(string.find(calls.warns[1], "o2", 1, true) ~= nil):eq(true)
  t.expect(#calls.warns[1] < 400):eq(true)
  t.expect(string.find(calls.logs[1], "2 created, 0 updated, 0 skipped, 0 unchanged, 1 failed", 1, true) ~= nil):eq(true)
end)

t.it("keeps the cursor when the page read fails", function()
  local calls = fixture({ state = { cursor = "c2", cycle = 1 }, page_error = "query failed", pages = {} })
  local ok = pcall(subject.load().run, nil, CONFIG)
  t.expect(ok):eq(false)
  t.expect(#calls.puts):eq(0)
end)

t.it("preview reports mandatory custom fields", function()
  local calls = fixture({ pages = {}, fields = {
    { key = "po", entityType = "PRINT_ORDER", mandatory = true },
    { key = "m1", entityType = "MOTIF", mandatory = true },
    { key = "opt", entityType = "PRINT_ORDER", mandatory = false },
    { key = "art", entityType = "ARTICLE", mandatory = true },
  } })
  local result = subject.load().run_one({ order = "id-1" }, true)
  t.expect(result.checks):deep_eq({
    "mandatory custom field `po` on PRINT_ORDER (it cannot be filled through v1)",
    "mandatory custom field `m1` on MOTIF (it cannot be filled through v1)",
  })
  subject.load().run_one({ order = "id-1" }, false)
  t.expect(calls.v1):eq(1)
end)

t.it("preview reports a configured substrate category Workflow does not have", function()
  fixture({ pages = {}, category = false, skipped = { { file = "f1", reason = "no link" } },
    cfg = { substrateCategoryId = 7, checkinTemplateGuid = "g", colorPolicyId = 3 } })
  local result = subject.load().run_one({ order = "id-1" }, true)
  t.expect(result.checks):deep_eq({
    "substrateCategoryId 7 set but not found in Workflow",
    "checkinTemplateGuid not checked: no public endpoint",
    "colorPolicyId not checked: no public endpoint",
    "motif file f1 skipped: no link",
  })
end)

t.it("preview reports nothing when all is well", function()
  local calls = fixture({ pages = {}, cfg = { substrateCategoryId = 7 } })
  local result = subject.load().run_one({ order = "id-1" }, true)
  t.expect(#result.checks):eq(0)
  t.expect(calls.v2):eq(1)
end)
