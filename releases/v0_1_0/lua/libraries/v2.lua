-- Durst Workflow public API v2. It has no colour-policy or check-in-template
-- endpoint, so those values cannot be checked here.

local http = ctx.script.load("http")

local M = {}

-- One page (0-indexed) of substrates. `more` is true when the page was full,
-- so another page may follow.
function M.substrates_page(page, limit)
  local body = http.call("POST", "/api/v2/substrate/list", { filterTerms = {}, page = page, limit = limit })
  local entities = type(body) == "table" and body.entities or nil
  if type(entities) ~= "table" then entities = {} end
  return { entities = entities, more = #entities >= limit }
end

-- Whether the substrate category exists; a 404 is a no.
function M.substrate_category_exists(id)
  local path = "/api/v2/substrate-category/" .. tostring(id)
  local result = http.request("GET", path)
  if result.status == 404 then return false end
  if result.status < 200 or result.status >= 300 then http.fail("GET", path, result) end
  return true
end

return M
