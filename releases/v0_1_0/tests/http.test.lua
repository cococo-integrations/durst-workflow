local t = require("test")
local subject = require("cococo.subject")

local function reply(status, body)
  return true, { status = status, headers = { ["content-type"] = "application/json" }, body = body }
end

-- Mocks configuration and the token store; returns the stored state.
local function fixture(token)
  local state = { token = token, writes = 0 }
  t.mock.host("ctx.config.get"):using(function(key)
    if key == "username" then return true, "api" end
    if key == "password" then return true, "pw" end
    return true, ""
  end)
  t.mock.host("ctx.store.get"):using(function()
    if state.token == nil then return true, nil end
    return true, { data = { token = state.token } }
  end)
  t.mock.host("ctx.store.put"):using(function(key, value)
    state.token = value.token
    state.writes = state.writes + 1
    return true, ""
  end)
  return state
end

t.it("logs in once and sends the token", function()
  fixture(nil)
  local logins, sent = 0, {}
  t.mock.host("ctx.device.http"):using(function(device, request)
    if request.path == "/api/v2/login" then
      logins = logins + 1
      return reply(200, '{"X-Auth-Token":"tok","userId":1,"username":"api"}')
    end
    sent[#sent + 1] = request
    return reply(200, '{"id":1}')
  end)
  local http = subject.load()
  local first = http.request("GET", "/api/v1/printOrders/1")
  http.request("GET", "/api/v1/printOrders/2")
  t.expect(first.status):eq(200)
  t.expect(first.body.id):eq(1)
  t.expect(logins):eq(1)
  t.expect(sent[2].headers["x-auth-token"]):eq("tok")
  t.expect(sent[2].headers["Accept"]):eq("application/json")
end)

t.it("re-logs in once on 401 and retries", function()
  fixture("stale")
  local logins, tokens = 0, {}
  t.mock.host("ctx.device.http"):using(function(device, request)
    if request.path == "/api/v2/login" then
      logins = logins + 1
      return reply(200, '{"X-Auth-Token":"fresh"}')
    end
    tokens[#tokens + 1] = request.headers["x-auth-token"]
    if request.headers["x-auth-token"] == "stale" then return reply(401, "") end
    return reply(200, "{}")
  end)
  local result = subject.load().request("GET", "/api/v1/printOrders")
  t.expect(result.status):eq(200)
  t.expect(logins):eq(1)
  t.expect(table.concat(tokens, ",")):eq("stale,fresh")
end)

t.it("raises after a second 401", function()
  fixture("stale")
  t.mock.host("ctx.device.http"):using(function(device, request)
    if request.path == "/api/v2/login" then return reply(200, '{"X-Auth-Token":"fresh"}') end
    return reply(401, "")
  end)
  local ok, err = pcall(subject.load().request, "GET", "/api/v1/printOrders")
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "durst http: unauthorized", 1, true) ~= nil):eq(true)
end)

t.it("refuses paths outside the Workflow APIs", function()
  fixture("tok")
  local calls = 0
  t.mock.host("ctx.device.http"):using(function() calls = calls + 1 return reply(200, "{}") end)
  local http = subject.load()
  t.expect((pcall(http.request, "GET", "/admin"))):eq(false)
  t.expect((pcall(http.request, "GET", "/api/../x"))):eq(false)
  t.expect((pcall(http.request, "GET", "/api/v1//x"))):eq(false)
  t.expect((pcall(http.request, "GET", "https://x"))):eq(false)
  t.expect(calls):eq(0)
end)

t.it("reports validation failures in the error", function()
  fixture("tok")
  t.mock.host("ctx.device.http"):returns(reply(400, '{"ok":false,"validationFailures":["name is mandatory","x is bad"]}'))
  local ok, err = pcall(subject.load().call, "POST", "/api/v1/printOrders", { name = "" })
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "name is mandatory; x is bad", 1, true) ~= nil):eq(true)
  t.expect(string.find(tostring(err), "POST /api/v1/printOrders returned HTTP 400", 1, true) ~= nil):eq(true)
end)

t.it("needs the password secret", function()
  fixture(nil)
  t.mock.host("ctx.config.get"):using(function(key)
    if key == "username" then return true, "api" end
    return true, ""
  end)
  t.mock.host("ctx.device.http"):returns(reply(200, "{}"))
  local ok, err = pcall(subject.load().request, "GET", "/api/v1/printOrders")
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "set the instance's password secret", 1, true) ~= nil):eq(true)
end)
