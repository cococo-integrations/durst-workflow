local t = require("test")
local subject = require("cococo.subject")

t.it("accepts only values shaped like an email address", function()
  local sync = subject.load()
  t.expect(sync.email(" ada@example.com ")):eq("ada@example.com")
  t.expect(sync.email("ask reception")):is_nil()
  t.expect(sync.email("a@b")):is_nil()
  t.expect(sync.email("two@@example.com")):is_nil()
  t.expect(sync.email("")):is_nil()
  t.expect(sync.email(nil)):is_nil()
end)

t.it("batches distinct externalId lookups into one aliased query and caches misses", function()
  local documents = {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    documents[#documents + 1] = document
    local data = {}
    for name, value in pairs(variables) do
      if value ~= "missing" then data["r" .. string.sub(name, 2)] = { id = "id_" .. value } end
    end
    return true, { data = data }
  end)
  local sync = subject.load()
  local cache = {}
  sync.prefetch_ids("getJobBy", { 11, "12", 11, "missing" }, cache)
  t.expect(#documents):eq(1)
  t.expect(documents[1]):eq("query Batch($v1: String, $v2: String, $v3: String) { r1: getJobBy(externalId: $v1) { id } r2: getJobBy(externalId: $v2) { id } r3: getJobBy(externalId: $v3) { id } }")
  t.expect(cache["11"]):eq("id_11")
  t.expect(cache["missing"]):eq("")
  t.expect(#documents):eq(1)
  sync.prefetch_ids("getJobBy", { 11, 12 }, cache)
  t.expect(#documents):eq(1)
end)

t.it("looks up records by another argument and type, such as orders' lines by id", function()
  local seen
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    seen = document
    return true, { data = { r1 = { orderLines = { { id = "ol_1", lineNumber = 100 } } } } }
  end)
  local sync = subject.load()
  local found = sync.lookup_by("getOrder", "id", "OrderID!", { "ord_1" }, "orderLines { id lineNumber }")
  t.expect(found.ord_1.orderLines[1].id):eq("ol_1")
  t.expect(seen):eq("query Batch($v1: OrderID!) { r1: getOrder(id: $v1) { orderLines { id lineNumber } } }")
  local count = 0
  for _ in pairs(sync.lookup_by("getOrder", "id", "OrderID!", {}, "id")) do count = count + 1 end
  t.expect(count):eq(0)
end)

t.it("stores no empty tables, which the store would turn into objects", function()
  local sync = subject.load()
  local stored = sync.compact({ retry = {}, cursor = "2026-12-08", offset = 0,
    lines = { ["11"] = { { jobId = 1 } }, ["12"] = {} }, onBoard = {} })
  t.expect(stored.retry):is_nil()
  t.expect(stored.onBoard):is_nil()
  t.expect(stored.lines["12"]):is_nil()
  t.expect(stored.lines["11"][1].jobId):eq(1)
  t.expect(stored.offset):eq(0)
  t.expect(stored.cursor):eq("2026-12-08")
  local kept = sync.compact({ retry = { "9785825" } })
  t.expect(kept.retry[1]):eq("9785825")
end)

t.it("sends a large lookup in requests of at most 100 values", function()
  local sizes = {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    local n, data = 0, {}
    for _ in pairs(variables) do n = n + 1 end
    sizes[#sizes + 1] = n
    return true, { data = data }
  end)
  local sync = subject.load()
  local values = {}
  for i = 1, 250 do values[i] = tostring(i) end
  sync.lookup_by("getJobBy", "externalId", "String", values, "id")
  t.expect(table.concat(sizes, ",")):eq("100,100,50")
  t.expect(sync.timing.calls):eq(3)
end)
