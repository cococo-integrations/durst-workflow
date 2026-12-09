-- The order sweep: walks the CoCoCo orders worth pushing (source.sweep_page),
-- page after page while the run budget lasts, pushing each into Durst Workflow (push.order). The sweep's
-- place is kept in state (push_state, key push): the cursor after the last
-- finished order, and how many full passes have completed (cycle). A run that
-- reaches the end of the list stores no cursor and starts over next time.

local sync = ctx.script.load("sync")
local source = ctx.script.load("source")
local push = ctx.script.load("push")
local mapping = ctx.script.load("mapping")
local http = ctx.script.load("http")
local v1 = ctx.script.load("v1")
local v2 = ctx.script.load("v2")

local M = {}

M.STATE_KEY = "push"
M.STATE_SCHEMA = "push_state"

local PAGE_SIZE = 25

-- An instance setting: from the configuration the entry point passed, else
-- read from the instance.
local function setting(config, key, default)
  if type(config) == "table" then
    if config[key] ~= nil then return config[key] end
    return default
  end
  local ok, value = ctx.config.get(key, default)
  if not ok then error("durst orders: could not read configuration " .. key .. ": " .. tostring(value)) end
  return value
end

local function mapping_config(config)
  return mapping.config(setting(config, "mapping", ""))
end

local function tally(counts, action)
  if action == "created" then
    counts.created = counts.created + 1
  elseif action == "updated" or action == "cancelled" then
    counts.updated = counts.updated + 1
  elseif action == "unchanged" then
    counts.unchanged = counts.unchanged + 1
  elseif action == "failed" then
    counts.failed = counts.failed + 1
  else
    counts.skipped = counts.skipped + 1
  end
end

local function log_line(done, counts)
  ctx.log.info("push orders · " .. done .. " orders (" .. counts.created .. " created, " .. counts.updated
    .. " updated, " .. counts.skipped .. " skipped, " .. counts.unchanged .. " unchanged, " .. counts.failed .. " failed) · workflow "
    .. http.timing.calls .. " calls " .. http.timing.ms .. "ms · cococo "
    .. sync.timing.calls .. " calls " .. sync.timing.ms .. "ms", nil)
end

-- Reads pages from the stored cursor and pushes their orders until the budget
-- is spent or the sweep wraps, storing the cursor after each page.
-- `input.batch` asks for a smaller page, to test with a few.
function M.run(input, config)
  local spent = sync.budget()
  local startFrom = setting(config, "startFrom", nil)
  if type(startFrom) ~= "string" or startFrom == "" then error("durst orders: startFrom is not configured") end
  local cfg = mapping_config(config)
  local state = sync.get_state(M.STATE_KEY, M.STATE_SCHEMA)
  local cycle = state.cycle or 0
  local cursor, wrapped = state.cursor, false
  local size = sync.batch_size(PAGE_SIZE, input)

  local counts = { created = 0, updated = 0, skipped = 0, unchanged = 0, failed = 0 }
  local results, done = {}, 0
  local reading = true
  while reading do
    local after = cursor
    local page = source.sweep_page(after, size, startFrom)
    local trees = source.orders(page.ids)
    local finished = 0
    for _, id in ipairs(page.ids) do
      if spent() then break end
      local tree = trees[tostring(id)]
      if tree == nil then
        results[#results + 1] = { order = tostring(id), action = "skipped" }
        tally(counts, "skipped")
      else
        local ok, result = pcall(push.order, tree, cfg, {})
        if not ok then
          local message = string.sub(tostring(result), 1, 300)
          ctx.log.warn("durst orders: order " .. tostring(id) .. " failed: " .. message, nil)
          results[#results + 1] = { order = tostring(id), error = message }
          tally(counts, "failed")
        else
          results[#results + 1] = result
          tally(counts, result.action)
        end
      end
      finished = finished + 1
    end
    done = done + finished

    if finished == #page.ids then
      if page.more then
        if page.cursor == nil then error("durst orders: the sweep has more orders but returned no cursor") end
        cursor = page.cursor
      else
        cursor = nil
        wrapped = true
        cycle = cycle + 1
      end
      -- A wrapped sweep starts over on the next run, not this one.
      reading = not wrapped and not spent()
    else
      -- Budget spent: the cursor after exactly the orders finished, the same
      -- list read as many as were done.
      if finished > 0 then cursor = source.sweep_page(after, finished, startFrom).cursor else cursor = after end
      reading = false
    end
    sync.put_state(M.STATE_KEY, { cursor = cursor, cycle = cycle }, M.STATE_SCHEMA)
  end
  log_line(done, counts)
  return { done = done, results = results, cursor = cursor, wrapped = wrapped }
end

-- The CoCoCo id of an order given as an id or an order number.
function M.resolve(value)
  if type(value) ~= "string" or value == "" then error("durst orders: order is required") end
  return source.order_number(value) or value
end

-- Entity types of custom fields this module writes to.
local WRITTEN_TYPES = { PRINT_ORDER = true, MOTIF = true }

-- Problems with the installation's values, one line each, for a preview.
local function installation_checks(cfg, result)
  local checks = {}
  for _, field in ipairs(v1.custom_fields()) do
    if field.mandatory == true and WRITTEN_TYPES[field.entityType] then
      checks[#checks + 1] = "mandatory custom field `" .. tostring(field.key) .. "` on " .. field.entityType
        .. " (it cannot be filled through v1)"
    end
  end
  local category = cfg.substrateCategoryId
  if category ~= nil and category ~= "" and not v2.substrate_category_exists(category) then
    checks[#checks + 1] = "substrateCategoryId " .. tostring(category) .. " set but not found in Workflow"
  end
  for _, key in ipairs({ "checkinTemplateGuid", "colorPolicyId" }) do
    if cfg[key] ~= nil and cfg[key] ~= "" then checks[#checks + 1] = key .. " not checked: no public endpoint" end
  end
  for _, skip in ipairs(result.skipped or {}) do
    checks[#checks + 1] = "motif file " .. tostring(skip.file) .. " skipped: " .. tostring(skip.reason)
  end
  return checks
end

-- Pushes (or with dryRun previews) one order, given by id or order number.
function M.run_one(input, dryRun)
  local given = type(input) == "table" and input.order or nil
  local id = M.resolve(given)
  local tree = source.order(id)
  if tree == nil then error("durst orders: order " .. tostring(given) .. " not found") end
  local cfg = mapping_config(nil)
  local result = push.order(tree, cfg, { dryRun = dryRun == true })
  if dryRun == true then result.checks = installation_checks(cfg, result) end
  ctx.log.info("order " .. tostring(given) .. " " .. result.action .. (dryRun == true and " (dry run)" or ""), nil)
  return result
end

return M
