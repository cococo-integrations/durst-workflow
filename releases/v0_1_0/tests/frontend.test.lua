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

t.it("contacts_by_external_ids keeps only id, externalId, isCompany, parentContactId", function()
  local calls = stub(function()
    return { status = 200, text = "", body = { entities = {
      { id = 7, externalId = "C1", isCompany = true, parentContactId = 3, amazonTransparencyClientSecret = "s" },
    } } }
  end)
  local found = subject.load().contacts_by_external_ids({ "C1", "C2" })
  t.expect(found.C1.id):eq(7)
  t.expect(found.C1.isCompany):eq(true)
  t.expect(found.C1.parentContactId):eq(3)
  t.expect(found.C1.amazonTransparencyClientSecret):is_nil()
  t.expect(found.C2):is_nil()
  t.expect(calls[1].path):eq("/frontend-api/contact/list")
  t.expect(calls[1].body.filterTerms[1].operator):eq("IN")
end)
