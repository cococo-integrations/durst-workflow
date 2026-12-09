-- Reads from CoCoCo: whole order trees, the sweep list of orders and the
-- substrates the pushes link to.

local sync = ctx.script.load("sync")

local M = {}

M.ORDER_SELECTION = "id orderNumber status poReference requiredDeliveryDate "
  .. "customer { id name email phone "
  .. "contacts { id firstName lastName email phone jobTitle } "
  .. "addresses { id addressType street1 street2 city state postalCode country isDefault } } "
  .. "contact { id } billingAddress { id } shippingAddress { id } "
  .. "orderLines { id lineNumber jobId job { id name jobNumber dueAt quantity "
  .. "components { id name quantity totalPages desiredSubstrateId "
  .. "finishedSize { width { millimeters } height { millimeters } } "
  .. "artworkFiles { id externalUri usageRole pageCount sortOrder } } } }"

-- What a state rebuild needs of an order's customer: the ids that are matched
-- to Workflow's company, contacts and addresses.
M.CUSTOMER_IDS = "id name contacts { id } addresses { id }"
M.ORDER_CUSTOMER_SELECTION = "id customer { " .. M.CUSTOMER_IDS .. " }"

-- Orders in these statuses are swept for pushing.
M.SWEEP_STATUSES = { "CONFIRMED", "IN_PRODUCTION", "ON_HOLD", "PARTIALLY_SHIPPED", "CANCELLED" }

local function present(value)
  if value == nil or json.isnull(value) then return nil end
  return value
end

local function run(document, variables)
  local data, err = sync.query(document, variables)
  if err then error("durst source: " .. err) end
  return data
end

-- One order with its tree, or nil when it does not exist. A failed query raises.
function M.order(id)
  local data = run("query Order($id: OrderID!) { getOrder(id: $id) { " .. M.ORDER_SELECTION .. " } }", { id = id })
  return present(data.getOrder)
end

-- Several orders in batched queries: id → order, for those that exist.
function M.orders(ids)
  return sync.lookup_by("getOrder", "id", "OrderID!", ids, M.ORDER_SELECTION)
end

-- Several orders with only their customer's ids: id → order, for those that exist.
function M.order_customers(ids)
  return sync.lookup_by("getOrder", "id", "OrderID!", ids, M.ORDER_CUSTOMER_SELECTION)
end

-- Several customers with only their ids: id → customer, for those that exist.
function M.customers(ids)
  return sync.lookup_by("getCustomer", "id", "CustomerID!", ids, M.CUSTOMER_IDS)
end

-- One page of sweepable order ids, oldest first.
function M.sweep_page(after, size, startFrom)
  -- The filter's scalar is an ISO 8601 timestamp; a bare date means midnight UTC.
  local since = startFrom
  if string.match(startFrom, "^%d%d%d%d%-%d%d%-%d%d$") then since = startFrom .. "T00:00:00Z" end
  local variables = {
    first = size,
    filter = {
      status = { ["in"] = M.SWEEP_STATUSES },
      createdAt = { gte = since },
    },
    sort = { { field = "CREATED_AT", direction = "ASC" } },
  }
  if after ~= nil then variables.after = after end
  local data = run("query Sweep($first: Int, $after: String, $filter: OrderFilterInput, $sort: [OrderSortInput!]) "
    .. "{ listOrders(first: $first, after: $after, filter: $filter, sort: $sort) "
    .. "{ edges { cursor node { id } } pageInfo { endCursor hasNextPage } } }", variables)
  local connection = data.listOrders or {}
  local ids = {}
  for _, edge in ipairs(connection.edges or {}) do ids[#ids + 1] = edge.node.id end
  local info = connection.pageInfo or {}
  return {
    ids = ids,
    cursor = present(info.endCursor),
    more = info.hasNextPage == true,
  }
end

-- externalId → CoCoCo id for the substrates that exist.
function M.substrates_by_external_ids(ids)
  local unique, seen, found = {}, {}, {}
  for _, id in ipairs(ids or {}) do
    local key = tostring(id)
    if not seen[key] then
      seen[key] = true
      unique[#unique + 1] = key
    end
  end
  for _, slice in ipairs(sync.chunks(unique, sync.MAX_BATCH)) do
    local after, more = nil, true
    while more do
      local variables = { first = #slice, filter = { externalId = { ["in"] = slice } } }
      if after ~= nil then variables.after = after end
      local data = run("query Substrates($first: Int, $after: String, $filter: SubstrateFilterInput) "
        .. "{ listSubstrates(first: $first, after: $after, filter: $filter) "
        .. "{ edges { node { id externalId } } pageInfo { endCursor hasNextPage } } }", variables)
      local connection = data.listSubstrates or {}
      for _, edge in ipairs(connection.edges or {}) do
        found[edge.node.externalId] = edge.node.id
      end
      local info = connection.pageInfo or {}
      after = present(info.endCursor)
      more = info.hasNextPage == true and after ~= nil
    end
  end
  return found
end

-- The id of the order with this order number, or nil.
function M.order_number(number)
  local data = run("query ByNumber($n: String!) { listOrders(first: 1, filter: { orderNumber: { eq: $n } }) "
    .. "{ edges { node { id } } } }", { n = number })
  local edges = (data.listOrders or {}).edges or {}
  if #edges == 0 then return nil end
  return edges[1].node.id
end

return M
