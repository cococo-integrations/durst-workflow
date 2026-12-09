local t = require("test")
local subject = require("cococo.subject")

-- Stubs the sync library: query goes to the mocked ctx.graphql.query, as the
-- real one does; lookup_by records its call.
local function stub(answer)
  local calls = { queries = {}, lookups = {} }
  local sync = {
    MAX_BATCH = 100,
    query = function(document, variables)
      calls.queries[#calls.queries + 1] = { document = document, variables = variables }
      local ok, result = answer(document, variables)
      if not ok then return nil, tostring(result) end
      return result.data, nil
    end,
    lookup_by = function(field, argument, argType, values, selection)
      calls.lookups[#calls.lookups + 1] = { field = field, argument = argument, argType = argType, values = values, selection = selection }
      local found = {}
      for _, v in ipairs(values) do found[v] = { id = v } end
      return found
    end,
    chunks = function(list, size)
      local slices, current = {}, {}
      for _, item in ipairs(list) do
        current[#current + 1] = item
        if #current == size then slices[#slices + 1] = current; current = {} end
      end
      if #current > 0 then slices[#slices + 1] = current end
      return slices
    end,
  }
  t.mock.host("ctx.script.load"):using(function() return sync end)
  return calls
end

t.it("sweep_page asks for sweep statuses from start_from, oldest first", function()
  local calls = stub(function()
    return true, { data = { listOrders = { edges = {}, pageInfo = { endCursor = json.null(), hasNextPage = false } } } }
  end)
  subject.load().sweep_page("cur1", 25, "2026-01-01")
  local sent = calls.queries[1].variables
  t.expect(sent.first):eq(25)
  t.expect(sent.after):eq("cur1")
  t.expect(sent.filter.status["in"][1]):eq("CONFIRMED")
  t.expect(sent.filter.status["in"][5]):eq("CANCELLED")
  t.expect(sent.filter.createdAt.gte):eq("2026-01-01T00:00:00Z")
  t.expect(sent.sort[1].field):eq("CREATED_AT")
  t.expect(sent.sort[1].direction):eq("ASC")
end)

t.it("sweep_page reports the end cursor and more", function()
  stub(function()
    return true, { data = { listOrders = {
      edges = { { cursor = "c1", node = { id = "o1" } }, { cursor = "c2", node = { id = "o2" } } },
      pageInfo = { endCursor = "c2", hasNextPage = true },
    } } }
  end)
  local page = subject.load().sweep_page(nil, 2, "2026-01-01")
  t.expect(#page.ids):eq(2)
  t.expect(page.ids[2]):eq("o2")
  t.expect(page.cursor):eq("c2")
  t.expect(page.more):eq(true)
end)

t.it("orders batches lookups", function()
  local calls = stub(function() return true, { data = {} } end)
  local found = subject.load().orders({ "o1", "o2" })
  t.expect(#calls.lookups):eq(1)
  t.expect(calls.lookups[1].field):eq("getOrder")
  t.expect(calls.lookups[1].argType):eq("OrderID!")
  t.expect(#calls.lookups[1].values):eq(2)
  t.expect(found.o2.id):eq("o2")
end)

t.it("reads light customer ids for a state rebuild", function()
  local calls = stub(function() return true, { data = {} } end)
  local source = subject.load()
  source.order_customers({ "o1" })
  source.customers({ "c1" })
  t.expect(calls.lookups[1].field):eq("getOrder")
  t.expect(calls.lookups[1].selection):eq("id customer { id name contacts { id } addresses { id } }")
  t.expect(calls.lookups[2].field):eq("getCustomer")
  t.expect(calls.lookups[2].argType):eq("CustomerID!")
  t.expect(calls.lookups[2].selection):eq("id name contacts { id } addresses { id }")
end)

t.it("order raises when the query fails", function()
  stub(function() return false, "boom" end)
  local source = subject.load()
  local ok, err = pcall(source.order, "o1")
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "boom", 1, true) ~= nil):eq(true)
end)

t.it("order returns nil for a missing order", function()
  stub(function() return true, { data = { getOrder = json.null() } } end)
  t.expect(subject.load().order("o1")):is_nil()
end)

t.it("substrates_by_external_ids maps externalId to id, chunked", function()
  local calls = stub(function(document, variables)
    local edges = {}
    for _, e in ipairs(variables.filter.externalId["in"]) do
      edges[#edges + 1] = { node = { id = "s_" .. e, externalId = e } }
    end
    return true, { data = { listSubstrates = { edges = edges, pageInfo = { endCursor = json.null(), hasNextPage = false } } } }
  end)
  local found = subject.load().substrates_by_external_ids({ "A", "B", "A" })
  t.expect(found.A):eq("s_A")
  t.expect(found.B):eq("s_B")
  t.expect(#calls.queries):eq(1)
end)

t.it("order_number finds an order id or nil", function()
  stub(function(document, variables)
    if variables.n == "42" then
      return true, { data = { listOrders = { edges = { { node = { id = "o42" } } } } } }
    end
    return true, { data = { listOrders = { edges = {} } } }
  end)
  local source = subject.load()
  t.expect(source.order_number("42")):eq("o42")
  t.expect(source.order_number("7")):is_nil()
end)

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

t.it("every document it sends has balanced braces and parentheses", function()
  local calls = stub(function(document, variables)
    return true, { data = {
      getOrder = { id = "o1" },
      listOrders = { edges = {}, pageInfo = { endCursor = json.null(), hasNextPage = false } },
      listSubstrates = { edges = {}, pageInfo = { endCursor = json.null(), hasNextPage = false } },
    } }
  end)
  local source = subject.load()
  source.order("o1")
  source.sweep_page(nil, 10, "2026-01-01")
  source.substrates_by_external_ids({ "A" })
  source.order_number("42")
  t.expect(#calls.queries):eq(4)
  for _, q in ipairs(calls.queries) do
    t.expect(balanced(q.document)):eq(true)
  end
end)
