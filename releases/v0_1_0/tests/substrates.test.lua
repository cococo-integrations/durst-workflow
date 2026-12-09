local t = require("test")
local subject = require("cococo.subject")

local function balanced(document)
  local braces, parens = 0, 0
  for i = 1, #document do
    local c = string.sub(document, i, i)
    if c == "{" then braces = braces + 1 elseif c == "}" then braces = braces - 1
    elseif c == "(" then parens = parens + 1 elseif c == ")" then parens = parens - 1 end
    if braces < 0 or parens < 0 then return false end
  end
  return braces == 0 and parens == 0
end

-- Stubs sync, v2 and source. `workflow` is the list of Workflow substrates
-- (one page), `existing` maps externalId -> CoCoCo id, `links` is the stored
-- state, `answer(variables)` is the upsert reply.
local function fixture(workflow, existing, links, answer, options)
  options = options or {}
  local calls = { upserts = {}, puts = {}, documents = {}, lookups = {}, pages = {}, warnings = {} }
  local stored = { links = links, page = options.page }
  local sync = {
    present = function(value)
      if value == nil or json.isnull(value) then return nil end
      return value
    end,
    first_error = function(errors)
      if type(errors) == "table" and #errors > 0 then return tostring(errors[1].message) end
      return nil
    end,
    budget = function()
      local checks = 0
      return function()
        checks = checks + 1
        return options.stop_after ~= nil and checks > options.stop_after
      end
    end,
    get_state = function() return stored end,
    put_state = function(key, state, schema)
      calls.puts[#calls.puts + 1] = { key = key, schema = schema, state = state }
      stored = state
    end,
    query = function(document, variables)
      calls.documents[#calls.documents + 1] = document
      calls.upserts[#calls.upserts + 1] = variables.input
      local ok, data = answer(variables.input)
      if not ok then return nil, data end
      return data, nil
    end,
  }
  local mapping = {
    checksum = function(value)
      return tostring(value.name) .. "|" .. tostring(value.thickness) .. "|" .. tostring(value.manufacturer)
    end,
  }
  local v2 = {
    substrates_page = function(page, limit)
      calls.limit = limit
      calls.pages[#calls.pages + 1] = page
      local entities = workflow[page + 1] or {}
      return { entities = entities, more = workflow[page + 2] ~= nil }
    end,
  }
  local source = {
    substrates_by_external_ids = function(ids)
      calls.lookups[#calls.lookups + 1] = ids
      local found = {}
      for _, id in ipairs(ids) do
        if existing[id] then found[id] = existing[id] end
      end
      return found
    end,
  }
  t.mock.host("ctx.script.load"):using(function(name)
    if name == "sync" then return sync end
    if name == "v2" then return v2 end
    if name == "mapping" then return mapping end
    return source
  end)
  t.mock.host("ctx.log.warn"):using(function(message)
    calls.warnings[#calls.warnings + 1] = message
  end)
  return calls
end

local function accept(input)
  return true, { upsertSubstrate = { substrate = { id = "c-new" }, errors = {} } }
end

t.it("links an existing CoCoCo substrate by the Workflow externalId without writing it", function()
  local calls = fixture({ { { id = 7, name = "Gloss", externalId = "SUB-1", thickness = 0.2 } } },
    { ["SUB-1"] = "c-1" }, {}, accept)
  local result = subject.load().run()
  t.expect(#calls.upserts):eq(0)
  t.expect(result.linked):eq(1)
  t.expect(result.created):eq(0)
  t.expect(calls.puts[1].state.links["7"].id):eq("c-1")
  t.expect(calls.puts[1].state.links["7"].owned):eq(false)
  t.expect(calls.puts[1].schema):eq("substrate_links")
end)

t.it("creates a missing substrate with a workflow: externalId", function()
  local calls = fixture({ { { id = 8, name = "Matt", externalId = "NOPE", thickness = 0.3, manufacturer = "Acme" } } },
    {}, {}, accept)
  local result = subject.load().run()
  t.expect(result.created):eq(1)
  local input = calls.upserts[1]
  t.expect(input.id):eq(nil)
  t.expect(input.externalId):eq("workflow:8")
  t.expect(input.name):eq("Matt")
  t.expect(input.manufacturer):eq("Acme")
  t.expect(input.thickness.value):eq(0.3)
  t.expect(input.thickness.unit):eq("MM")
  t.expect(calls.puts[1].state.links["8"].id):eq("c-new")
  t.expect(calls.puts[1].state.links["8"].owned):eq(true)
  t.expect(balanced(calls.documents[1])):eq(true)
end)

t.it("updates a substrate it already links", function()
  local calls = fixture({ { { id = 9, name = "Silk", externalId = "X", thickness = 0.25 } } },
    {}, { ["9"] = { id = "c-9", owned = true, fingerprint = "old" } }, accept)
  local result = subject.load().run()
  t.expect(result.updated):eq(1)
  local input = calls.upserts[1]
  t.expect(input.id):eq("c-9")
  t.expect(input.name):eq("Silk")
  t.expect(input.externalId):eq(nil)
  t.expect(balanced(calls.documents[1])):eq(true)
  t.expect(#calls.lookups):eq(0)
end)

t.it("keeps earlier links when one upsert is rejected", function()
  local calls = fixture({ {
    { id = 1, name = "Good" },
    { id = 2, name = "Bad" },
  } }, {}, { ["5"] = { id = "c-5", owned = true, fingerprint = "x" } }, function(input)
    if input.name == "Bad" then
      return true, { upsertSubstrate = { substrate = json.null(), errors = { { path = "name", message = "refused" } } } }
    end
    return true, { upsertSubstrate = { substrate = { id = "c-good" }, errors = {} } }
  end)
  local result = subject.load().run()
  t.expect(result.created):eq(1)
  t.expect(result.failed):eq(1)
  local last = calls.puts[#calls.puts].state.links
  t.expect(last["1"].id):eq("c-good")
  t.expect(last["5"].id):eq("c-5")
  t.expect(last["2"]):eq(nil)
end)

t.it("workflow_id finds the Workflow id for a CoCoCo substrate", function()
  fixture({}, {}, { ["3"] = { id = "c-3", owned = true, fingerprint = "a" }, ["4"] = { id = "c-4", owned = false, fingerprint = "b" } }, accept)
  local substrates = subject.load()
  t.expect(substrates.workflow_id("c-4")):eq(4)
  t.expect(substrates.workflow_id("nope")):eq(nil)
end)

t.it("never writes a substrate it only linked", function()
  local calls = fixture({ { { id = 7, name = "Renamed", externalId = "SUB-1" } } }, {},
    { ["7"] = { id = "c-1", owned = false, fingerprint = "stale" } }, accept)
  local result = subject.load().run()
  t.expect(#calls.upserts):eq(0)
  t.expect(result.unchanged):eq(1)
  t.expect(result.updated):eq(0)
end)

t.it("skips an owned substrate whose fields did not change", function()
  local calls = fixture({ { { id = 9, name = "Silk", thickness = 0.25 } } }, {},
    { ["9"] = { id = "c-9", owned = true, fingerprint = "Silk|0.25|" } }, accept)
  local result = subject.load().run()
  t.expect(#calls.upserts):eq(0)
  t.expect(result.unchanged):eq(1)
end)

t.it("resumes from the stored page after a budget stop", function()
  local calls = fixture({ { { id = 1, name = "A" } }, { { id = 2, name = "B" } }, { { id = 3, name = "C" } } },
    {}, {}, accept, { stop_after = 1 })
  local stopped = subject.load().run()
  t.expect(stopped.more):eq(true)
  t.expect(stopped.page):eq(1)
  t.expect(#calls.pages):eq(1)
  t.expect(calls.puts[#calls.puts].state.page):eq(1)
  -- The next run starts at the stored page and clears it at the last page.
  local again = fixture({ { { id = 1, name = "A" } }, { { id = 2, name = "B" } }, { { id = 3, name = "C" } } },
    {}, { ["1"] = { id = "c-new", owned = true, fingerprint = "A||" } }, accept, { page = 1 })
  local finished = subject.load().run()
  t.expect(finished.more):is_nil()
  t.expect(again.pages[1]):eq(1)
  t.expect(#again.pages):eq(2)
  t.expect(again.puts[#again.puts].state.page):eq(nil)
end)

t.it("drops an owned link whose update is rejected", function()
  local calls = fixture({ { { id = 4, name = "Bad" } } }, {},
    { ["4"] = { id = "c-4", owned = true, fingerprint = "old" } }, function()
      return true, { upsertSubstrate = { substrate = json.null(), errors = { { path = "name", message = "refused" } } } }
    end)
  local result = subject.load().run()
  t.expect(result.failed):eq(1)
  t.expect(calls.puts[1].state.links["4"]):eq(nil)
  t.expect(#calls.warnings):eq(1)
  t.expect(string.find(calls.warnings[1], "4", 1, true) ~= nil):eq(true)
  t.expect(string.find(calls.warnings[1], "refused", 1, true) ~= nil):eq(true)
end)
