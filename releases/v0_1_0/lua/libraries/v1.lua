-- Durst Workflow public API v1: companies, print orders, items and motifs.

local http = ctx.script.load("http")

local M = {}

local ORDERS = "/api/v1/printOrders"

local function order_path(orderId) return ORDERS .. "/" .. tostring(orderId) end
local function item_path(orderId, itemId) return order_path(orderId) .. "/printOrderItems/" .. tostring(itemId) end
local function motif_path(orderId, itemId, motifId) return item_path(orderId, itemId) .. "/motifs/" .. tostring(motifId) end

function M.company_create(body) return http.call("POST", "/api/v1/customers/companies/create", body) end
function M.company_get(id) return http.call("GET", "/api/v1/customers/companies/" .. tostring(id)) end
function M.company_update(id, body) return http.call("PUT", "/api/v1/customers/companies/" .. tostring(id), body) end

function M.order_create(body) return http.call("POST", ORDERS .. "/create", body) end
function M.order_get(id) return http.call("GET", order_path(id)) end
function M.order_update(id, body) return http.call("PUT", order_path(id), body) end
function M.order_delete(id) return http.call("DELETE", order_path(id)) end

-- Every print order (the endpoint takes no paging or filter parameters).
function M.orders_all()
  local body = http.call("GET", ORDERS)
  if type(body) ~= "table" then return {} end
  return body
end

function M.item_create(orderId, body) return http.call("POST", order_path(orderId) .. "/printOrderItems/create", body) end
function M.item_update(orderId, itemId, body) return http.call("PUT", item_path(orderId, itemId), body) end
function M.item_delete(orderId, itemId) return http.call("DELETE", item_path(orderId, itemId)) end

function M.motif_create(orderId, itemId, body) return http.call("POST", item_path(orderId, itemId) .. "/motifs/create", body) end
function M.motif_delete(orderId, itemId, motifId) return http.call("DELETE", motif_path(orderId, itemId, motifId)) end

-- Workflow's motif PATCH supports the status field only.
function M.motif_status(orderId, itemId, motifId, status)
  return http.call("PATCH", motif_path(orderId, itemId, motifId), { status = status })
end

local VALIDATE = {
  company = function() return "/api/v1/customers/companies/validate" end,
  order = function() return ORDERS .. "/validate" end,
  item = function(orderId) return order_path(orderId) .. "/printOrderItems/validate" end,
  motif = function(orderId, itemId) return item_path(orderId, itemId) .. "/motifs/validate" end,
}

-- Asks Workflow whether it would accept `body`. Returns { ok, failures }.
function M.validate(kind, body, orderId, itemId)
  local path = VALIDATE[kind]
  if path == nil then error("durst v1: unknown validation kind " .. tostring(kind)) end
  local target = path(orderId, itemId)
  local result = http.request("POST", target, body)
  local answer = result.body
  if type(answer) == "table" and type(answer.validationFailures) == "table" and #answer.validationFailures > 0 then
    return { ok = false, failures = answer.validationFailures }
  end
  if result.status >= 200 and result.status < 300 and not (type(answer) == "table" and answer.ok == false) then
    return { ok = true, failures = {} }
  end
  if type(answer) == "table" and answer.ok == false then return { ok = false, failures = {} } end
  http.fail("POST", target, result)
end

-- The custom field definitions of print orders and of motifs, in one list,
-- each tagged with its entityType when Workflow did not say.
function M.custom_fields()
  local fields = {}
  local sources = {
    { path = ORDERS .. "/customFields", entityType = "PRINT_ORDER" },
    { path = "/api/v1/motifs/customFields", entityType = "MOTIF" },
  }
  for _, source in ipairs(sources) do
    local body = http.call("GET", source.path)
    if type(body) == "table" then
      for _, definition in ipairs(body) do
        if type(definition) == "table" and definition.entityType == nil then definition.entityType = source.entityType end
        fields[#fields + 1] = definition
      end
    end
  end
  return fields
end

-- Creates the production jobs of an order. Returns the jobs.
function M.create_production_jobs(orderId)
  local body = http.call("POST", order_path(orderId) .. "/createProductionJobs", {})
  if type(body) ~= "table" then return {} end
  return body
end

return M
