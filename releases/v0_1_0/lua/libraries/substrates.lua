-- Substrates: Durst Workflow's reference data, synced into CoCoCo. Each
-- Workflow substrate is linked to a CoCoCo one; the links are kept in state
-- (Workflow id as text -> CoCoCo id) so the order push can resolve them.

local sync = ctx.script.load("sync")
local v2 = ctx.script.load("v2")
local source = ctx.script.load("source")
local mapping = ctx.script.load("mapping")

local M = {}

M.STATE_KEY = "substrates"
M.STATE_SCHEMA = "substrate_links"

local PAGE_SIZE = 100

local UPSERT = "mutation UpsertSubstrate($input: UpsertSubstrateInput!) "
  .. "{ upsertSubstrate(input: $input) { substrate { id } errors { path message } } }"

-- Returns (cocoId, nil) when written, (nil, message) when the platform
-- rejected the write. A failed call raises, leaving the state as last saved.
local function upsert(input)
  local data, err = sync.query(UPSERT, { input = input })
  if err then error("durst substrates: " .. err) end
  local payload = data.upsertSubstrate or {}
  local rejected = sync.first_error(payload.errors)
  if rejected then return nil, rejected end
  local substrate = sync.present(payload.substrate)
  if type(substrate) ~= "table" or substrate.id == nil then return nil, "no substrate returned" end
  return substrate.id, nil
end

local function thickness_of(w)
  local value = sync.present(w.thickness)
  if type(value) ~= "number" then return nil end
  return { value = value, unit = "MM" }
end

-- Changes when the Workflow fields this sync writes change.
local function fingerprint_of(w)
  return mapping.checksum({
    name = sync.present(w.name) or "",
    thickness = sync.present(w.thickness) or "",
    manufacturer = sync.present(w.manufacturer) or "",
  })
end

local function load_state()
  local state = sync.get_state(M.STATE_KEY, M.STATE_SCHEMA)
  local links = {}
  for key, link in pairs(state.links or {}) do links[key] = link end
  return links, state.page
end

local function save_state(links, page)
  sync.put_state(M.STATE_KEY, { links = links, page = page }, M.STATE_SCHEMA)
end

function M.run(input, config)
  local counts = { linked = 0, updated = 0, created = 0, unchanged = 0, failed = 0 }
  local links, stored_page = load_state()
  local spent = sync.budget()
  local page, more = stored_page or 0, true
  while more and not spent() do
    local result = v2.substrates_page(page, PAGE_SIZE)
    -- One lookup for the page's unlinked substrates' externalIds.
    local ids = {}
    for _, w in ipairs(result.entities) do
      local external = sync.present(w.externalId)
      if links[tostring(w.id)] == nil and external ~= nil then ids[#ids + 1] = external end
    end
    local existing = {}
    if #ids > 0 then existing = source.substrates_by_external_ids(ids) end
    for _, w in ipairs(result.entities) do
      local key = tostring(w.id)
      local external = sync.present(w.externalId)
      local link = links[key]
      if link ~= nil then
        -- Only substrates this sync created are written; adopted ones belong
        -- to whatever else maintains them.
        local fingerprint = fingerprint_of(w)
        if link.owned and link.fingerprint ~= fingerprint then
          local _, err = upsert({
            id = link.id,
            name = w.name,
            thickness = thickness_of(w),
            manufacturer = sync.present(w.manufacturer),
          })
          if err then
            ctx.log.warn("durst substrates: update of Workflow substrate " .. key .. " rejected, link dropped: " .. err, { workflowId = key })
            links[key] = nil
            counts.failed = counts.failed + 1
          else
            links[key] = { id = link.id, owned = true, fingerprint = fingerprint }
            counts.updated = counts.updated + 1
          end
        else
          counts.unchanged = counts.unchanged + 1
        end
      elseif external ~= nil and existing[external] ~= nil then
        -- Linked only. Once the platform can add an identity to a substrate
        -- another integration owns, write the Workflow identity here.
        links[key] = { id = existing[external], owned = false, fingerprint = fingerprint_of(w) }
        counts.linked = counts.linked + 1
      else
        local cocoId, err = upsert({
          externalId = "workflow:" .. key,
          name = w.name,
          thickness = thickness_of(w),
          manufacturer = sync.present(w.manufacturer),
        })
        if err then
          ctx.log.warn("durst substrates: create of Workflow substrate " .. key .. " rejected: " .. err, { workflowId = key })
          counts.failed = counts.failed + 1
        else
          links[key] = { id = cocoId, owned = true, fingerprint = fingerprint_of(w) }
          counts.created = counts.created + 1
        end
      end
    end
    more = result.more
    page = page + 1
    -- The next page to read; none once the last page is done.
    save_state(links, more and page or nil)
  end
  -- The budget stopped it with pages left: say where the next run resumes.
  if more then
    counts.more = true
    counts.page = page
  end
  return counts
end

-- The Workflow id linked to a CoCoCo substrate, or nil.
function M.workflow_id(cocoSubstrateId)
  local links = load_state()
  for key, link in pairs(links) do
    if link.id == cocoSubstrateId then return tonumber(key) end
  end
  return nil
end

return M
