-- The one door to Durst Workflow: logs in with the instance's credentials,
-- keeps the session token in the store and sends every request through the
-- bound "workflow" device. Only the Workflow APIs are reachable.

local M = {}

local STATE_SCHEMA = "token_state"
local STATE_KEY = "token"

-- Calls and milliseconds spent waiting for Workflow this run, for the run log.
M.timing = { calls = 0, ms = 0, max = 0 }

-- A relative path under the public APIs or the frontend API.
local function check_path(path)
  if type(path) ~= "string" or not (string.match(path, "^/api/v[12]/") or string.match(path, "^/frontend%-api/")) then
    error("durst http: path must be under /api/v1/, /api/v2/ or /frontend-api/")
  end
  if not string.match(path, "^/[%w%-%._~/{}]*$") then error("durst http: invalid path " .. path) end
  if string.find(path, "..", 1, true) or string.find(path, "//", 1, true) then
    error("durst http: path may not contain .. or //")
  end
  return path
end

local function decode(text)
  if text == nil or text == "" then return nil end
  local ok, value = pcall(json.decode, text)
  if ok then return value end
  return nil
end

-- One request on the device, timed. Returns { status, body, text }.
local function send(method, path, body, query, token)
  local headers = { Accept = "application/json" }
  local payload = nil
  if body ~= nil then
    headers["Content-Type"] = "application/json"
    payload = json.encode(body)
  end
  if token then headers["x-auth-token"] = token end
  local started = time.now():epoch_millis()
  local ok, response = ctx.device.http("workflow", {
    method = method,
    path = path,
    query = query or {},
    headers = headers,
    body = payload,
    timeoutMs = 30000,
  })
  local ms = time.now():epoch_millis() - started
  M.timing.calls = M.timing.calls + 1
  M.timing.ms = M.timing.ms + ms
  if ms > M.timing.max then M.timing.max = ms end
  if not ok then error("durst http: " .. method .. " " .. path .. " failed: " .. tostring(response)) end
  local text = response.body or ""
  return { status = response.status, body = decode(text), text = text }
end

local function credentials()
  local _, username = ctx.config.get("username", "")
  local _, password = ctx.config.get("password", "")
  if type(password) ~= "string" or password == "" then
    error("durst http: set the instance's password secret")
  end
  if type(username) ~= "string" or username == "" then error("durst http: username is not configured") end
  return username, password
end

local function stored_token()
  local ok, container = ctx.store.get(STATE_KEY, STATE_SCHEMA)
  if ok and type(container) == "table" and type(container.data) == "table" then
    local token = container.data.token
    if type(token) == "string" and token ~= "" then return token end
  end
  return nil
end

local function login()
  local username, password = credentials()
  local result = send("POST", "/api/v2/login", { username = username, password = password }, nil, nil)
  if result.status < 200 or result.status >= 300 then
    error("durst http: login failed with HTTP " .. tostring(result.status))
  end
  local token = type(result.body) == "table" and result.body["X-Auth-Token"] or nil
  if type(token) ~= "string" or token == "" then error("durst http: login returned no X-Auth-Token") end
  local ok, err = ctx.store.put(STATE_KEY, { token = token }, STATE_SCHEMA)
  if not ok then error("durst http: token write failed: " .. tostring(err)) end
  return token
end

-- Sends a request and returns { status, body, text } whatever the status,
-- except that a 401 logs in again once and retries.
function M.request(method, path, body, query)
  check_path(path)
  local token = stored_token() or login()
  local result = send(method, path, body, query, token)
  if result.status == 401 then
    token = login()
    result = send(method, path, body, query, token)
    if result.status == 401 then error("durst http: unauthorized") end
  end
  return result
end

-- The text of a failed response: its validation failures, else its start.
function M.message(result)
  local body = result.body
  if type(body) == "table" and type(body.validationFailures) == "table" and #body.validationFailures > 0 then
    return table.concat(body.validationFailures, "; ")
  end
  return string.sub(result.text or "", 1, 300)
end

-- Raises for a response that is not a success.
function M.fail(method, path, result)
  error("durst http: " .. method .. " " .. path .. " returned HTTP " .. tostring(result.status) .. ": " .. M.message(result))
end

-- Like request, returning the decoded body and raising on a non-2xx status.
function M.call(method, path, body, query)
  local result = M.request(method, path, body, query)
  if result.status < 200 or result.status >= 300 then M.fail(method, path, result) end
  return result.body
end

return M
