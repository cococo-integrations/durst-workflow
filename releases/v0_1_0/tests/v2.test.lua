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

t.it("substrates_page reports more when a full page came back", function()
  stub(function(method, path, body)
    t.expect(path):eq("/api/v2/substrate/list")
    t.expect(body.page):eq(0)
    return { status = 200, text = "", body = { entities = { { id = 1 }, { id = 2 } }, meta = {} } }
  end)
  local v2 = subject.load()
  t.expect(v2.substrates_page(0, 2).more):eq(true)
  t.expect(v2.substrates_page(0, 3).more):eq(false)
end)

t.it("substrate_category_exists treats 404 as missing", function()
  stub(function(method, path)
    if path == "/api/v2/substrate-category/1" then return { status = 200, body = {}, text = "" } end
    return { status = 404, text = "" }
  end)
  local v2 = subject.load()
  t.expect(v2.substrate_category_exists(1)):eq(true)
  t.expect(v2.substrate_category_exists(2)):eq(false)
end)
