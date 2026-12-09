-- Durst Workflow frontend API: the contact list, which the public API lacks.

local http = ctx.script.load("http")

local M = {}

local MAX_IDS = 100

-- The contacts whose externalId is in `ids`: externalId -> { id, externalId,
-- isCompany, parentContactId }. Only those four fields are kept; contact
-- records carry secrets that must not travel further.
function M.contacts_by_external_ids(ids)
  local found = {}
  local unique, seen = {}, {}
  for _, id in ipairs(ids or {}) do
    local key = tostring(id)
    if not seen[key] then
      seen[key] = true
      unique[#unique + 1] = key
    end
  end
  for first = 1, #unique, MAX_IDS do
    local slice = {}
    for i = first, math.min(first + MAX_IDS - 1, #unique) do slice[#slice + 1] = unique[i] end
    local body = http.call("POST", "/frontend-api/contact/list", {
      filterTerms = { { property = "externalId", operator = "IN", value = slice } },
      page = 0,
      limit = #slice,
    })
    local entities = type(body) == "table" and body.entities or nil
    for _, contact in ipairs(type(entities) == "table" and entities or {}) do
      if contact.externalId ~= nil then
        found[tostring(contact.externalId)] = {
          id = contact.id,
          externalId = contact.externalId,
          isCompany = contact.isCompany,
          parentContactId = contact.parentContactId,
        }
      end
    end
  end
  return found
end

return M
