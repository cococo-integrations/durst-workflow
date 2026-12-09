local t = require("test")
local subject = require("cococo.subject")

-- Stubs the http library with a recorder answering from `answers`.
local function stub(answer)
  local calls = {}
  local http = {
    request = function(method, path, body, query)
      calls[#calls + 1] = { method = method, path = path, body = body, query = query }
      return answer(method, path, body, query)
    end,
  }
  http.call = function(method, path, body, query)
    local result = http.request(method, path, body, query)
    return result.body
  end
  http.fail = function(method, path, result) error("failed " .. path) end
  t.mock.host("ctx.script.load"):using(function() return http end)
  return calls
end

t.it("motif_status sends PATCH with only status", function()
  local calls = stub(function() return { status = 200, body = { id = 5 }, text = "" } end)
  subject.load().motif_status(1, 2, 3, "DONE")
  t.expect(calls[1].method):eq("PATCH")
  t.expect(calls[1].path):eq("/api/v1/printOrders/1/printOrderItems/2/motifs/3")
  t.expect(calls[1].body.status):eq("DONE")
  local keys = 0
  for _ in pairs(calls[1].body) do keys = keys + 1 end
  t.expect(keys):eq(1)
end)

t.it("validate reports failures", function()
  stub(function() return { status = 400, body = { ok = false, validationFailures = { "bad" } }, text = "" } end)
  local result = subject.load().validate("order", { name = "x" })
  t.expect(result.ok):eq(false)
  t.expect(result.failures[1]):eq("bad")
end)

t.it("custom_fields tags both definition lists", function()
  stub(function(method, path)
    if path == "/api/v1/printOrders/customFields" then return { status = 200, body = { { key = "a" } }, text = "" } end
    return { status = 200, body = { { key = "b" } }, text = "" }
  end)
  local fields = subject.load().custom_fields()
  t.expect(#fields):eq(2)
  t.expect(fields[1].entityType):eq("PRINT_ORDER")
  t.expect(fields[2].entityType):eq("MOTIF")
end)

t.it("creates with POST .../create and updates with PUT, deletes with DELETE", function()
  local calls = stub(function() return { status = 200, body = {}, text = "" } end)
  local v1 = subject.load()
  v1.company_create({}); v1.company_update(1, {})
  v1.order_create({}); v1.order_update(2, {}); v1.order_delete(2)
  v1.item_create(2, {}); v1.item_update(2, 3, {}); v1.item_delete(2, 3)
  v1.motif_create(2, 3, {}); v1.motif_delete(2, 3, 4)
  v1.create_production_jobs(2)
  local expected = {
    "POST /api/v1/customers/companies/create",
    "PUT /api/v1/customers/companies/1",
    "POST /api/v1/printOrders/create",
    "PUT /api/v1/printOrders/2",
    "DELETE /api/v1/printOrders/2",
    "POST /api/v1/printOrders/2/printOrderItems/create",
    "PUT /api/v1/printOrders/2/printOrderItems/3",
    "DELETE /api/v1/printOrders/2/printOrderItems/3",
    "POST /api/v1/printOrders/2/printOrderItems/3/motifs/create",
    "DELETE /api/v1/printOrders/2/printOrderItems/3/motifs/4",
    "POST /api/v1/printOrders/2/createProductionJobs",
  }
  t.expect(#calls):eq(#expected)
  for i, want in ipairs(expected) do t.expect(calls[i].method .. " " .. calls[i].path):eq(want) end
end)
