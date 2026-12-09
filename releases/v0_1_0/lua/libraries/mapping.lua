-- CoCoCo -> Durst Workflow mapping rules, with no I/O: every function takes
-- CoCoCo data (and the mapping configuration) and returns Workflow request
-- bodies or decisions. Keys whose value is absent are left out of the bodies.

local M = {}

M.DEFAULTS = {
  linkType = "SMB",
  pathPrefixes = {},
  checkinTemplateGuid = nil,
  colorPolicyId = nil,
  substrateCategoryId = nil,
  motifStatus = { replaced = nil, cancelled = nil },
}

-- Mapping configuration: the defaults with the instance's JSON object merged
-- over them; `motifStatus` merges key by key.
function M.config(raw)
  local given = raw
  if type(raw) == "string" then
    local text = string.trim(raw)
    if text == "" then
      given = {}
    else
      local ok, decoded = pcall(json.decode, text)
      if not ok or type(decoded) ~= "table" then error("durst mapping: mapping is not a JSON object") end
      given = decoded
    end
  end
  if given == nil or json.isnull(given) then given = {} end
  local cfg = { linkType = M.DEFAULTS.linkType, pathPrefixes = {}, motifStatus = {} }
  for key, value in pairs(given) do
    if key == "motifStatus" and type(value) == "table" then
      for k, v in pairs(value) do cfg.motifStatus[k] = v end
    elseif not json.isnull(value) then
      cfg[key] = value
    end
  end
  return cfg
end

local function present(value)
  if value == nil or json.isnull(value) then return nil end
  if type(value) == "string" and string.trim(value) == "" then return nil end
  return value
end

local function put(body, key, value)
  value = present(value)
  if value ~= nil then body[key] = value end
end

local function ref(id)
  id = present(id)
  if id == nil then return nil end
  return { id = id }
end

-- ---------------------------------------------------------------- Artwork

-- A CoCoCo artwork URI as a Workflow file link, or nil and the reason.
function M.link(uri, cfg)
  uri = present(uri)
  if uri == nil then return nil, "no externalUri" end
  for _, rule in ipairs(cfg.pathPrefixes or {}) do
    local from = rule.from
    if type(from) == "string" and from ~= "" and string.sub(uri, 1, #from) == from then
      return { fileInfoType = cfg.linkType, uri = (rule.to or "") .. string.sub(uri, #from + 1) }
    end
  end
  return nil, "no path prefix matches " .. uri
end

function M.motifs(component, cfg)
  local files = {}
  for _, file in ipairs(component.artworkFiles or {}) do
    if file.usageRole == "ARTWORK" then files[#files + 1] = file end
  end
  table.sort(files, function(a, b)
    local x, y = a.sortOrder, b.sortOrder
    if x == nil or json.isnull(x) then x = math.huge end
    if y == nil or json.isnull(y) then y = math.huge end
    if x ~= y then return x < y end
    return tostring(a.id) < tostring(b.id)
  end)
  local motifs, skipped = {}, {}
  local size = component.finishedSize or {}
  for index, file in ipairs(files) do
    local link, reason = M.link(file.externalUri, cfg)
    if link == nil then
      skipped[#skipped + 1] = { file = file.id, reason = reason }
    else
      local name = component.name
      if #files > 1 then name = tostring(name) .. " (" .. tostring(index) .. ")" end
      local body = { name = name, externalId = file.id, pdfFileLink = link }
      put(body, "numberCopies", component.quantity)
      put(body, "widthMm", size.width and size.width.millimeters)
      put(body, "heightMm", size.height and size.height.millimeters)
      put(body, "pages", present(file.pageCount) or component.totalPages)
      put(body, "checkinTemplateGuid", cfg.checkinTemplateGuid)
      body.colorPolicyReference = ref(cfg.colorPolicyId)
      motifs[#motifs + 1] = { key = file.id, body = body }
    end
  end
  return motifs, skipped
end

-- ---------------------------------------------------------------- Bodies

function M.company(customer)
  local body = { externalId = customer.id, contacts = {}, addresses = {} }
  put(body, "companyName", customer.name)
  put(body, "email", customer.email)
  put(body, "telephoneNumber", customer.phone)
  for _, contact in ipairs(customer.contacts or {}) do
    local c = { externalId = contact.id }
    put(c, "firstname", contact.firstName)
    put(c, "lastname", contact.lastName)
    put(c, "email", contact.email)
    put(c, "telephoneNumber", contact.phone)
    put(c, "position", contact.jobTitle)
    body.contacts[#body.contacts + 1] = c
  end
  for _, address in ipairs(customer.addresses or {}) do
    local a = {}
    put(a, "address1", address.street1)
    put(a, "address2", address.street2)
    put(a, "place", address.city)
    put(a, "state", address.state)
    put(a, "zipCode", address.postalCode)
    put(a, "addressType", address.addressType)
    if address.isDefault ~= nil and not json.isnull(address.isDefault) then a.defaultAddress = address.isDefault end
    body.addresses[#body.addresses + 1] = a
  end
  return body
end

function M.order(order, refs)
  local body = { name = order.orderNumber, orderNumber = order.orderNumber, externalId = order.id }
  put(body, "comment", order.poReference)
  body.customerReference = ref(refs.customer)
  body.invoiceAddressReference = ref(refs.billingAddress)
  return body
end

-- A value as text; integral numbers without a decimal point; nil when absent.
local function label(value)
  value = present(value)
  if value == nil then return nil end
  if type(value) == "number" and value == math.floor(value) then return string.format("%d", value) end
  return tostring(value)
end

-- refs: { deliveryContact?, deliveryAddress?, substrate?, orderDeliveryDate? }
function M.item(line, job, refs, cfg)
  local body = { name = job.name, externalId = job.id }
  local parts = {}
  local jobNumber, lineNumber = label(job.jobNumber), label(line.lineNumber)
  if jobNumber ~= nil then parts[#parts + 1] = "Job " .. jobNumber end
  if lineNumber ~= nil then parts[#parts + 1] = "order line " .. lineNumber end
  if #parts > 0 then body.comment = table.concat(parts, " · ") end
  local date = present(job.dueAt) or present(refs.orderDeliveryDate)
  if date ~= nil then body.deliveryDate = string.sub(date, 1, 10) end
  body.deliveryContactReference = ref(refs.deliveryContact)
  body.deliveryAddressReference = ref(refs.deliveryAddress)
  if present(refs.substrate) ~= nil then
    body.substrateReference = ref(refs.substrate)
  else
    body.substrateCategoryReference = ref(cfg.substrateCategoryId)
  end
  return body
end

-- ---------------------------------------------------------------- Checksum

local function sum(text)
  local a, b = 0, 0
  for i = 1, #text do
    local byte = string.byte(text, i) or 0
    a = (a * 31 + byte) % 65536
    b = (b * 37 + byte + i) % 65536
  end
  return string.format("%04x%04x%x", a, b, #text % 4096)
end

-- A short stable checksum of a value; it only tells "changed" from "unchanged".
function M.checksum(value)
  return sum(json.encode(value, { sort_keys = true }))
end

return M
