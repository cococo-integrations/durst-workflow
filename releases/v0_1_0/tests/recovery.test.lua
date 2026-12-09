local t = require("test")
local subject = require("cococo.subject")

-- Fakes for what recovery reads and writes; `o` sets Workflow's orders, the
-- CoCoCo trees, the frontend's answer and state already stored.
local function fixture(o)
  local f = { puts = {}, stored = o.stored or {}, lookups = {}, logs = {}, reads = {}, cleared = {} }
  local libraries = {
    sync = {
      -- Spent once `stopAfter` checks have passed, or at once with `expired`.
      budget = function()
        local checks = 0
        return function()
          checks = checks + 1
          return o.expired == true or (o.stopAfter ~= nil and checks > o.stopAfter)
        end
      end,
      get_state = function(key, schema) return f.stored[schema .. "/" .. key] or {} end,
      put_state = function(key, state, schema)
        f.puts[#f.puts + 1] = { key = key, schema = schema }
        f.stored[schema .. "/" .. key] = state
      end,
    },
    push = {
      CUSTOMER_SCHEMA = "customer_sent", ORDER_SCHEMA = "order_sent",
      RECOVERY_KEY = "recovery", RECOVERY_SCHEMA = "recovery_state", PENDING_SCHEMA = "create_pending",
      pending_key = function(kind, id) return "pending:" .. kind .. ":" .. id end,
      clear_pending = function(kind, id)
        f.cleared[#f.cleared + 1] = kind .. ":" .. id
        f.stored["create_pending/pending:" .. kind .. ":" .. id] = nil
      end,
      -- Same contract as push's: contacts by externalId, addresses by index.
      remember_company = function(state, customer, answer)
        state.id = answer.id
        state.contacts, state.addresses = {}, {}
        for _, c in ipairs(answer.contacts or {}) do state.contacts[c.externalId] = c.id end
        for i, a in ipairs(customer.addresses or {}) do
          if answer.addresses[i] ~= nil then state.addresses[a.id] = answer.addresses[i].id end
        end
      end,
    },
    v1 = {
      orders_all = function() return o.workflow or {} end,
      company_get = function(id)
        f.read = (f.read or 0) + 1
        if o.companyFails then error("company down") end
        return o.company
      end,
    },
    source = {
      order_customers = function(ids)
        f.reads[#f.reads + 1] = table.concat(ids, ",")
        local out = {}
        for _, id in ipairs(ids) do
          if id == o.badId then error("bad id " .. id) end
          out[id] = (o.trees or {})[id]
        end
        return out
      end,
      customers = function(ids)
        local out = {}
        for _, id in ipairs(ids) do out[id] = (o.customers or {})[id] end
        return out
      end,
    },
    frontend = { contacts_by_external_ids = function(ids)
      f.lookups[#f.lookups + 1] = ids
      if o.frontendFails then error("frontend down") end
      return o.contacts or {}
    end },
  }
  t.mock.host("ctx.script.load"):using(function(name) return libraries[name] end)
  t.mock.host("ctx.log.info"):using(function(message) f.logs[#f.logs + 1] = message end)
  t.mock.host("ctx.log.warn"):returns(nil)
  return f
end

local function workflow_order()
  return {
    id = 11, externalId = "ord_1",
    printOrderItems = {
      { id = 21, externalId = "job_1", motifs = { { id = 31, externalId = "f1" }, { id = 32, externalId = "f2" } } },
      { id = 22, externalId = "job_2", motifs = {} },
    },
  }
end

local function tree()
  return { id = "ord_1", customer = { id = "cus_1", contacts = { { id = "con_1" } } } }
end

t.it("rebuilds order state from Workflow orders with CoCoCo externalIds", function()
  local f = fixture({ workflow = { workflow_order() }, trees = { ord_1 = tree() }, contacts = {} })
  local result = subject.load().run()
  t.expect(result.orders):eq(1)
  local state = f.stored["order_sent/order:ord_1"]
  t.expect(state.id):eq(11)
  t.expect(state.fingerprint):eq("/")
  t.expect(state.cancelled):eq(false)
  t.expect(state.items.job_1.id):eq(21)
  t.expect(state.items.job_1.fingerprint):eq("")
  t.expect(state.items.job_2.id):eq(22)
  t.expect(state.motifs):is_nil()
  t.expect(#f.logs):eq(1)
end)

t.it("ignores Workflow orders that are not CoCoCo's", function()
  local f = fixture({
    workflow = { { id = 12, externalId = "manual-7", printOrderItems = {} }, { id = 13, printOrderItems = {} } },
    trees = {},
  })
  local result = subject.load().run()
  t.expect(result.orders):eq(0)
  t.expect(#f.puts):eq(0)
end)

t.it("rebuilds customer state from the frontend lookup", function()
  local f = fixture({
    workflow = { workflow_order() }, trees = { ord_1 = tree() },
    contacts = { cus_1 = { id = 500, externalId = "cus_1", isCompany = true } },
    company = { id = 500, contacts = { { id = 601, externalId = "con_1" } }, addresses = { { id = 701 }, { id = 702 } } },
  })
  local result = subject.load().run()
  t.expect(result.customers):eq(1)
  t.expect(f.stored["customer_sent/customer:cus_1"].id):eq(500)
  t.expect(f.stored["customer_sent/customer:cus_1"].fingerprint):eq("")
  t.expect(f.stored["recovery_state/recovery"]):is_nil()
end)

t.it("rebuilds customer contacts and addresses from the Workflow company", function()
  local f = fixture({
    workflow = { workflow_order() },
    trees = { ord_1 = { id = "ord_1", customer = {
      id = "cus_1", contacts = { { id = "con_1" } }, addresses = { { id = "adr_1" }, { id = "adr_2" } } } } },
    contacts = { cus_1 = { id = 500, externalId = "cus_1" } },
    company = { id = 500, contacts = { { id = 601, externalId = "con_1" } }, addresses = { { id = 701 }, { id = 702 } } },
  })
  subject.load().run()
  local customer = f.stored["customer_sent/customer:cus_1"]
  t.expect(customer.contacts):deep_eq({ con_1 = 601 })
  t.expect(customer.addresses):deep_eq({ adr_1 = 701, adr_2 = 702 })
end)

t.it("blocks a found customer whose company cannot be read", function()
  local f = fixture({
    workflow = { workflow_order() }, trees = { ord_1 = tree() },
    contacts = { cus_1 = { id = 500, externalId = "cus_1" } }, companyFails = true,
  })
  local result = subject.load().run()
  t.expect(result.unresolved):deep_eq({ "cus_1" })
  t.expect(f.stored["recovery_state/recovery"].blocked.cus_1):eq(true)
  t.expect(f.stored["customer_sent/customer:cus_1"]):is_nil()
end)

t.it("blocks customers the frontend could not resolve", function()
  local f = fixture({ workflow = { workflow_order() }, trees = { ord_1 = tree() }, contacts = {} })
  local result = subject.load().run()
  t.expect(result.customers):eq(0)
  t.expect(result.unresolved):deep_eq({ "cus_1" })
  t.expect(f.stored["recovery_state/recovery"].blocked.cus_1):eq(true)
end)

t.it("blocks customers when the frontend call fails", function()
  local f = fixture({ workflow = { workflow_order() }, trees = { ord_1 = tree() }, frontendFails = true })
  local result = subject.load().run()
  t.expect(result.orders):eq(1)
  t.expect(result.unresolved):deep_eq({ "cus_1" })
  t.expect(f.stored["recovery_state/recovery"].blocked.cus_1):eq(true)
end)

local function remote(id, external)
  return { id = id, externalId = external, printOrderItems = {} }
end

local function owned(id, customer)
  return { id = id, customer = { id = customer, contacts = {}, addresses = {} } }
end

t.it("reads CoCoCo only for Workflow orders without state", function()
  local f = fixture({
    workflow = { remote(11, "ord_1"), remote(12, "ord_2") },
    trees = { ord_2 = owned("ord_2", "cus_2") },
    stored = { ["order_sent/order:ord_1"] = { id = 11, fingerprint = "f" } },
  })
  local result = subject.load().run()
  t.expect(f.reads):deep_eq({ "ord_2" })
  t.expect(result.orders):eq(1)
  t.expect(f.stored["order_sent/order:ord_2"].id):eq(12)
end)

t.it("stops between batches at the budget and blocks the customers it has not matched", function()
  local f = fixture({
    workflow = { remote(11, "ord_1"), remote(12, "ord_2") },
    trees = { ord_1 = owned("ord_1", "cus_1"), ord_2 = owned("ord_2", "cus_2") },
    stopAfter = 3,
  })
  local recovery = subject.load()
  recovery.BATCH = 1
  local result = recovery.run()
  t.expect(result.stopped):eq(true)
  t.expect(f.reads):deep_eq({ "ord_1" })
  t.expect(f.stored["order_sent/order:ord_1"].id):eq(11)
  t.expect(f.stored["order_sent/order:ord_2"]):is_nil()
  t.expect(#f.lookups):eq(0)
  t.expect(f.stored["recovery_state/recovery"].blocked.cus_1):eq(true)
  t.expect(result.pending):deep_eq({ "cus_1" })
end)

t.it("lists a batch CoCoCo cannot read as unresolved and carries on", function()
  local f = fixture({
    workflow = { remote(11, "bad-1"), remote(12, "ord_2") },
    trees = { ord_2 = owned("ord_2", "cus_2") },
    badId = "bad-1",
  })
  local recovery = subject.load()
  recovery.BATCH = 1
  local result = recovery.run()
  t.expect(result.unresolved):deep_eq({ "bad-1", "cus_2" })
  t.expect(f.stored["order_sent/order:ord_2"].id):eq(12)
  t.expect(result.stopped):is_nil()
end)

t.it("matches a customer blocked earlier, whatever orders Workflow holds", function()
  local f = fixture({
    workflow = {},
    stored = { ["recovery_state/recovery"] = { blocked = { cus_9 = true } } },
    customers = { cus_9 = { id = "cus_9", contacts = {}, addresses = {} } },
    contacts = { cus_9 = { id = 900, externalId = "cus_9" } },
    company = { id = 900, contacts = {}, addresses = {} },
  })
  local result = subject.load().run()
  t.expect(result.customers):eq(1)
  t.expect(f.stored["customer_sent/customer:cus_9"].id):eq(900)
  t.expect(f.stored["recovery_state/recovery"].blocked):is_nil()
end)

t.it("unblocks a customer whose interrupted company create never reached Workflow", function()
  local f = fixture({
    workflow = {},
    stored = {
      ["recovery_state/recovery"] = { blocked = { cus_9 = true } },
      ["create_pending/pending:customer:cus_9"] = { kind = "customer" },
    },
    customers = { cus_9 = { id = "cus_9", contacts = {}, addresses = {} } },
    contacts = {},
  })
  local result = subject.load().run()
  t.expect(#result.unresolved):eq(0)
  t.expect(f.cleared):deep_eq({ "customer:cus_9" })
  t.expect(f.stored["recovery_state/recovery"].blocked):is_nil()
  t.expect(f.stored["customer_sent/customer:cus_9"]):is_nil()
end)

t.it("checks the budget in the customer pass", function()
  local f = fixture({
    workflow = { remote(11, "ord_1") },
    trees = { ord_1 = owned("ord_1", "cus_1") },
    stopAfter = 2,
  })
  local result = subject.load().run()
  t.expect(result.stopped):eq(true)
  t.expect(result.orders):eq(1)
  t.expect(#f.lookups):eq(0)
  t.expect(result.pending):deep_eq({ "cus_1" })
  t.expect(f.stored["recovery_state/recovery"].blocked.cus_1):eq(true)
end)
