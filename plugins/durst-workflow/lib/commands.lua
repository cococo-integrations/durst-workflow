-- Dependencies are injected so argument handling and failure reporting can be
-- tested without running live integration Actions.
return function(api, emit)
  local INTEGRATION_ID = "com.wearecococo.durst-workflow"
  local commands = {}

  local instance_query = [[query DurstInstance($id: IntegrationInstanceID!) {
    getIntegrationInstance(id: $id) { id name integrationId version status }
  }]]
  local discovery = [[query DurstInstances($after: String) {
    listIntegrationInstances(first: 100, after: $after) {
      edges { node { id name integrationId version status } }
      pageInfo { hasNextPage endCursor }
    }
  }]]
  local mutation = [[mutation DurstAction($input: RunIntegrationActionInput!) {
    runIntegrationAction(input: $input) { result errors { path message } }
  }]]

  local function instances()
    local matches, seenPages = {}, {}
    local after = json.null()
    while true do
      local page = api(discovery, { after = after }).listIntegrationInstances
      if type(page) ~= "table" or type(page.edges) ~= "table" or type(page.pageInfo) ~= "table" then
        error("Instance discovery returned no valid page; supply an explicit igi_... ID")
      end
      for _, edge in ipairs(page.edges) do
        local node = edge.node
        if type(node) == "table" and node.integrationId == INTEGRATION_ID then matches[#matches + 1] = node end
      end
      if page.pageInfo.hasNextPage ~= true then return matches end
      local next_page = page.pageInfo.endCursor
      if type(next_page) ~= "string" or next_page == "" or seenPages[next_page] then
        error("Instance discovery pagination did not advance; supply an explicit igi_... ID")
      end
      seenPages[next_page] = true
      after = next_page
    end
  end

  local function instance(id)
    if id == nil then
      local matches = instances()
      if #matches == 0 then error("No Durst Workflow instance found in the selected environment") end
      if #matches > 1 then
        local choices = {}
        for _, value in ipairs(matches) do
          choices[#choices + 1] = tostring(value.name) .. " (" .. value.id .. ", " .. tostring(value.status) .. ")"
        end
        error("Several Durst Workflow instances found; give an instance ID first: " .. table.concat(choices, "; "))
      end
      return matches[1]
    end
    local value = api(instance_query, { id = id }).getIntegrationInstance
    if value == nil or json.isnull(value) then error("Integration instance not found: " .. id) end
    if value.integrationId ~= INTEGRATION_ID then error("Selected instance is not a Durst Workflow integration") end
    return value
  end

  -- Splits an optional leading igi_... instance ID from the other arguments.
  local function split(...)
    local args = { ... }
    if type(args[1]) == "string" and string.match(args[1], "^igi_") then
      return args[1], args[2], args[3]
    end
    return nil, args[1], args[2]
  end

  local function object(raw, usage)
    if raw == nil then return json.object() end
    if type(raw) ~= "string" or not string.match(raw, "^%s*{") then error("Input must be a JSON object. " .. usage) end
    local ok, value = pcall(json.decode, raw)
    if not ok then error("Input is not valid JSON. " .. usage) end
    return value
  end

  -- One line per order: "ORDER action (N writes)" or "ORDER FAILED: error",
  -- followed by its details (entry_details).
  -- A failed order's entry is { order, error } with no action field.
  local function order_line(entry)
    if type(entry) ~= "table" then return tostring(entry) end
    if entry.error ~= nil and not json.isnull(entry.error) then
      return tostring(entry.order) .. " FAILED: " .. tostring(entry.error)
    end
    local line = tostring(entry.order) .. " " .. tostring(entry.action or "unknown")
    if type(entry.writes) == "number" then line = line .. " (" .. entry.writes .. " writes)" end
    return line
  end

  local function list(value)
    if type(value) == "table" and not json.isnull(value) then return value end
    return {}
  end

  -- What an entry did not do, indented under its order line: Workflow's
  -- validation failures (preview), changes not sent and skipped files.
  local function entry_details(entry)
    if type(entry) ~= "table" then return end
    for _, failure in ipairs(list(entry.validation)) do emit("  validation: " .. tostring(failure)) end
    for _, note in ipairs(list(entry.notSent)) do emit("  not sent: " .. tostring(note)) end
    for _, skip in ipairs(list(entry.skipped)) do
      if type(skip) == "table" then
        emit("  skipped: " .. tostring(skip.file) .. ": " .. tostring(skip.reason))
      else
        emit("  skipped: " .. tostring(skip))
      end
    end
  end

  local function print_orders(result)
    if type(result) ~= "table" then emit(json.encode(result)) return end
    local entries = result.results
    if type(entries) ~= "table" then entries = { result } end
    for _, entry in ipairs(entries) do
      emit(order_line(entry))
      entry_details(entry)
    end
    if type(result.checks) == "table" then
      for _, check in ipairs(result.checks) do emit("check: " .. tostring(check)) end
    end
    if result.done ~= nil then
      emit("done: " .. tostring(result.done) .. (result.wrapped == true and " (sweep wrapped)" or ""))
    end
  end

  local function run(id, name, input, printer)
    local selected = instance(id)
    if selected.status ~= "ACTIVE" then
      error("Integration instance must be ACTIVE; current status: " .. tostring(selected.status))
    end
    local payload = api(mutation, { input = { instanceId = selected.id, name = name, input = input } }).runIntegrationAction
    if payload == nil or json.isnull(payload) then error("Action returned no payload") end
    if type(payload.errors) == "table" and #payload.errors > 0 then
      error("Action " .. name .. " failed: " .. json.encode(payload.errors))
    end
    local result = payload.result
    if result == nil then result = json.null() end
    if printer then printer(result) else emit(json.encode(result)) end
    return result
  end

  commands.instances = function() emit(json.encode(json.array(instances()))) end

  commands.status = function(...)
    local id = split(...)
    emit(json.encode(instance(id)))
  end

  -- Raw read-only GET against the Workflow v1 or v2 API, without contract
  -- checks. The Action refuses any other path.
  commands.get = function(...)
    local usage = [[Usage: cococo durst-workflow get [INSTANCE_ID] /api/v1/...|/api/v2/... [JSON_QUERY], e.g. /api/v2/substrate-category/1]]
    local id, path, raw = split(...)
    if type(path) ~= "string" or not string.match(path, "^/") then error(usage) end
    local input = { path = path }
    if raw ~= nil then input.query = object(raw, usage) end
    run(id, "dump_endpoint", input)
  end

  commands.run = function(...)
    local usage = "Usage: cococo durst-workflow run [INSTANCE_ID] ACTION [JSON]"
    local id, name, raw = split(...)
    if type(name) ~= "string" or name == "" then error(usage) end
    run(id, name, object(raw, usage))
  end

  local function order_command(name, verb)
    return function(...)
      local id, order = split(...)
      if type(order) ~= "string" or order == "" then
        error("Usage: cococo durst-workflow " .. verb .. " [INSTANCE_ID] ORDER (CoCoCo order id or number)")
      end
      run(id, name, { order = order }, print_orders)
    end
  end
  commands.preview = order_command("preview_order", "preview")
  commands.push = order_command("push_order", "push")

  commands.substrates = function(...)
    local id = split(...)
    run(id, "sync_substrates", json.object())
  end

  return commands
end
