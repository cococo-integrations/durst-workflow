-- Entry points for the manifest's timer and Actions. Their sources hold no
-- logic: each only calls one of these. The timer pushes only when the instance
-- configuration enables it; every Action runs whatever the setting.

local M = {}

local TRIM_LIMIT = 20
local MAX_TEXT = 2000

local function head(list, limit)
  local kept = {}
  for i = 1, math.min(#list, limit) do kept[i] = list[i] end
  return kept, #list
end

-- The first TRIM_LIMIT items of a top-level array, or of each array directly
-- under a top-level object. Returns the trimmed body and the original counts.
local function trim(body)
  if type(body) ~= "table" or json.isnull(body) then return body, nil end
  if #body > 0 then
    local kept, count = head(body, TRIM_LIMIT)
    return kept, { items = count }
  end
  local counts = {}
  for key, value in pairs(body) do
    if type(value) == "table" and not json.isnull(value) and #value > 0 then
      body[key], counts[key] = head(value, TRIM_LIMIT)
    end
  end
  return body, counts
end

local function dump_endpoint(input)
  if type(input) ~= "table" then error("durst dump_endpoint: input must be an object with a path") end
  if input.method ~= nil and string.upper(tostring(input.method)) ~= "GET" then
    error("durst dump_endpoint: only GET is allowed")
  end
  if input.query ~= nil and type(input.query) ~= "table" then error("durst dump_endpoint: query must be an object") end
  -- Only the Workflow v1 and v2 APIs: the frontend API returns contact
  -- secrets and tokens, and is read only by the state rebuild.
  if type(input.path) ~= "string" or not string.match(input.path, "^/api/v[12]/") then
    error("durst dump_endpoint: path must be under /api/v1/ or /api/v2/")
  end
  local response = ctx.script.load("http").request("GET", input.path, nil, input.query)
  local result = { status = response.status }
  if response.body ~= nil then
    result.body, result.counts = trim(response.body)
  else
    local text = response.text or ""
    result.text = string.sub(text, 1, MAX_TEXT)
    result.truncated = #text > MAX_TEXT
  end
  return result
end

local function production_jobs(input)
  local orders = ctx.script.load("orders")
  local given = type(input) == "table" and input.order or nil
  local id = orders.resolve(given)
  local state = ctx.script.load("sync").get_state("order:" .. tostring(id), ctx.script.load("push").ORDER_SCHEMA)
  if state.id == nil then error("order " .. tostring(given) .. " has not been sent to Workflow") end
  local jobs = ctx.script.load("v1").create_production_jobs(state.id)
  ctx.log.info("order " .. tostring(given) .. " production jobs created in Workflow order " .. tostring(state.id), nil)
  return { order = tostring(id), workflowOrder = state.id, jobs = jobs }
end

local function sync_status()
  local sync = ctx.script.load("sync")
  local orders = ctx.script.load("orders")
  local substrates = ctx.script.load("substrates")
  local pushState = sync.get_state(orders.STATE_KEY, orders.STATE_SCHEMA)
  local linkState = sync.get_state(substrates.STATE_KEY, substrates.STATE_SCHEMA)
  local links = 0
  for _ in pairs(linkState.links or {}) do links = links + 1 end
  return {
    push = { cursor = pushState.cursor, cycle = pushState.cycle or 0 },
    substrates = { links = links, page = linkState.page },
  }
end

function M.timer(name, config)
  if name ~= "push_orders" then error("durst: no timer named " .. tostring(name) .. "; expected push_orders") end
  if type(config) ~= "table" or config.schedulePush ~= true then
    ctx.log.info("timer push_orders is disabled in the instance configuration; skipping", nil)
    return nil
  end
  return ctx.script.load("orders").run(nil, config)
end

function M.command(name, input)
  if name == "preview_order" then return ctx.script.load("orders").run_one(input, true) end
  if name == "push_order" then return ctx.script.load("orders").run_one(input, false) end
  if name == "push_orders" then return ctx.script.load("orders").run(input, nil) end
  if name == "sync_substrates" then return ctx.script.load("substrates").run(input, nil) end
  if name == "create_production_jobs" then return production_jobs(input) end
  if name == "dump_endpoint" then return dump_endpoint(input) end
  if name == "rebuild_state" then return ctx.script.load("recovery").run() end
  if name == "sync_status" then return sync_status() end
  error("durst: no command named " .. tostring(name))
end

return M
