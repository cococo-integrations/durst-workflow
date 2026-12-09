register {
  name = "Durst Workflow",
  namespace = "durst-workflow",
  capabilities = { "graphql" },
}

-- Every command takes an optional integration instance ID (igi_...) first;
-- without one, the single Durst Workflow instance in the selected environment
-- is used.
--
--   cococo durst-workflow instances
--   cococo durst-workflow status
--   cococo durst-workflow get /api/v2/substrate-category/1
--   cococo durst-workflow preview ORD-1001
--   cococo durst-workflow push ORD-1001
--   cococo durst-workflow substrates
--   cococo durst-workflow run push_orders '{"batch":5}'
local commands = require("lib.commands")(graphql, print)
exports.instances = commands.instances
exports.status = commands.status
exports.get = commands.get
exports.preview = commands.preview
exports.push = commands.push
exports.substrates = commands.substrates
exports.run = commands.run
