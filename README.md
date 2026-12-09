# Durst Workflow for CoCoCo

A [CoCoCo](https://wearecococo.com) module that pushes CoCoCo orders into
[Durst Workflow](https://www.durst-group.com) (the Print Management Server),
keeping the structure of the work intact:

- **customers**, with their contacts and addresses;
- **orders**, as Workflow print orders;
- **jobs**, as print order items;
- **printable components**, as motifs, each with its artwork as a file path.

Orders flow one way, CoCoCo → Workflow. Substrates are the exception: they are
Workflow's reference data and flow Workflow → CoCoCo.

The module owns everything the integration needs:
- the integration and its published release;
- a network, and an HTTP device pointing at your Workflow server;
- the service account the integration runs as, with its IAM policy;
- the installed integration instance.

> **Status: 0.1.0 preview, for review with Durst.** It was built from the
> Workflow PMS OpenAPI documents (2.1.17) and has not yet run against a
> Workflow server. The [questions for Durst](#questions-for-durst) list what
> only a real server, or Durst, can answer.

## Quick start

Add the module to your stack:

```hcl
variable "workflow_url" {}
variable "workflow_username" {}
variable "integration_bot_email" {}

module "durst_workflow" {
  source = "github:cococo-integrations/durst-workflow"
  ref    = "v0.1.0"
  inputs = {
    workflow_url = var.workflow_url        # e.g. https://workflow.example.com/pms
    username     = var.workflow_username
    bot_email    = var.integration_bot_email
    start_from   = "2026-12-01"
  }
}
```

Then lock the module, check and apply:

```sh
cococo modules install .          # downloads and locks the module; commit cococo.modules.lock.json
cococo check .
cococo plan .
cococo apply .
```

Then:

1. **Set the Workflow password** on the integration instance. It's a
   write-only secret named `password`: set it in CoCoCo after the instance
   exists. Never put it in configuration or a variables file.
2. **Run `sync_substrates` first**, so items can be sent with the right media
   (see [Substrates](#substrates)).
3. **Preview an order** with `preview_order`. It builds the Workflow bodies,
   validates them with Workflow and reports problems; it writes nothing.
4. **Push one order** with `push_order` and look at it in Workflow.
5. **Turn on `schedule_push`** once that looks right. The timer then runs every
   5 minutes.

To upgrade, change `ref` to a newer tag, run `cococo modules update .`, and
review the plan. The instance always runs the release the module publishes.

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `workflow_url` | yes | | Workflow server base URL **including `/pms`**, e.g. `https://workflow.example.com/pms`. The platform must be able to reach it. |
| `username` | yes | | Workflow API username. |
| `bot_email` | yes | | Email of the service account the integration runs as. |
| `start_from` | yes | | Only orders from this date (`YYYY-MM-DD`) onward are pushed, so an existing backlog is not flooded into Workflow. |
| `mapping` | no | empty | JSON object of mapping overrides; see [Mapping](#mapping). |
| `schedule_push` | no | `false` | Push orders every 5 minutes. |
| `instance_name` | no | `Durst Workflow` | Name of the installed instance. |
| `network_name` | no | `Durst Workflow` | Name of the network grouping the device. |
| `device_identifier` | no | `durst-workflow-api` | Unique device identifier. Changing it replaces the device. |

The instance configuration keys are `mapping`, `schedulePush` and `startFrom`,
plus `username`. The password is the instance secret `password`.

## When an order is sent

An order is sent once its status is **confirmed or later** (not draft, not
cancelled) and at least one of its jobs has a component with artwork. Until
then it is left alone. After it is sent, later changes are pushed on the next
run: the order, then each item, then each motif, using a fingerprint per
record so unchanged records cost nothing. Every Workflow record carries the
CoCoCo id in its `externalId`, so running again updates rather than duplicates.

The scheduled run walks the sweepable orders (confirmed, in production, on
hold, partially shipped and cancelled, created on or after `start_from`)
oldest first, a page of 25 at a time, page after page until its 45-second
budget is spent; the next run carries on from there. A print order or
company create whose answer was lost (a timeout, say) leaves a marker. The
next run then looks for the print order by `externalId` and adopts it rather
than creating it again. A company is not created again: its customer is
blocked until `rebuild_state` matches it (see [Recovery](#recovery)).

Lift and other sources are not special: the module reads CoCoCo only, whatever
wrote the data.

## How CoCoCo maps to Workflow

| CoCoCo | Workflow | API | Key (`externalId`) |
| --- | --- | --- | --- |
| Customer + contacts + addresses | Customer company + contacts + addresses | v1 `customers/companies` | CoCoCo customer id; contact id on each contact |
| Order | Print order (`orderNumber` = CoCoCo order number, customer, invoice address) | v1 `printOrders` | CoCoCo order id |
| Job (via its order line) | Print order item (name, delivery date, delivery contact and address, substrate) | v1 `printOrders/{id}/printOrderItems` | CoCoCo job id; job number and order line number in `comment` |
| Component + artwork file | Motif (width and height in mm, pages, copies, PDF link, check-in template, colour policy) | v1 `.../motifs` | CoCoCo component artwork file id |
| Substrate | Substrate (read only) | v2 `substrate/list` | see [Substrates](#substrates) |

- **Every customer is sent as a company.** Workflow's individual customers are
  not used.
- **Item = job, not order line.** An item has one substrate and one delivery,
  which is what a job is. An order line without a job is not sent. The item's
  substrate comes from the job's first component with an `ARTWORK` file.
- **Motif = one printable file of a component.** A component with two artwork
  files becomes two motifs. A component is sent when it has at least one
  artwork file, whatever its kind. Copies come from the component quantity,
  size from the finished size.
- **No custom field values.** Workflow's v1 API cannot write custom field
  values, so CoCoCo ids travel in `externalId` and the human-readable job and
  order line numbers go in the item `comment`. Preview reads the custom field
  definitions and reports any marked mandatory, since a create would fail.
- **Addresses** have no `externalId` in v1. The module keeps the Workflow
  address id against the CoCoCo address id in its state.
- Writes go level by level (order, items, motifs): v1 updates are shallow.

## Mapping

The `mapping` input is a JSON object merged over the defaults. Empty keeps the
defaults. Values are installation specific, so none are hard-coded. Preview
checks `substrateCategoryId` against Workflow and reports mandatory custom
fields; `checkinTemplateGuid` and `colorPolicyId` have no public endpoint to
check them against and are listed as not checked.

| Key | Meaning |
| --- | --- |
| `linkType` | Workflow file link type for artwork: `SMB` (default), `LOCAL` or `HTTP`. |
| `pathPrefixes` | List of `{ "from": ..., "to": ... }` rewrites from CoCoCo artwork paths to paths Workflow can read. |
| `checkinTemplateGuid` | Check-in template GUID given to every motif. |
| `colorPolicyId` | Colour policy given to every motif. |
| `substrateCategoryId` | Fallback substrate category for items whose job has no linked substrate. |
| `motifStatus` | `{ "replaced": ..., "cancelled": ... }`: motif status values; see below. |

```json
{
  "linkType": "SMB",
  "pathPrefixes": [
    { "from": "file:///mnt/artwork/", "to": "\\\\fileserver\\artwork\\" }
  ],
  "checkinTemplateGuid": "…",
  "substrateCategoryId": "…"
}
```

### Artwork paths

Artwork is shared as **file paths in folders Workflow can read**, not signed
links. The source is the `externalUri` of a component's `ARTWORK` files. The
first `pathPrefixes` entry whose `from` matches the start of that URI is
replaced by its `to`, and the result is sent as the motif's PDF link with
`linkType`.

- **Each prefix needs a trailing slash**, on `from` and on `to`, so a prefix
  matches whole folders.
- An artwork file with no `externalUri`, or none matching a prefix, cannot be
  sent. Its motif is skipped and the run logs why. Getting files into the
  shared folder is outside this module.

### `motifStatus`

`motifStatus.replaced` and `motifStatus.cancelled` are the Workflow motif
status values used when work has started. They are **unset** until Durst
supply the values. Until then:

- an artwork change on a motif in production is **not sent**: no new motif is
  created beside the old one, and the run reports "artwork changed after
  production started; set motifStatus.replaced or resolve in Workflow". It is
  retried on every run, so it goes through once the value is set;
- a cancelled order's unstarted motifs are not marked; the run logs the change
  it would have made.

## Substrates

Substrates flow **Workflow → CoCoCo**. `sync_substrates` lists Workflow
substrates and, for each one:

1. **Already linked:** update the CoCoCo substrate this integration owns.
2. **Matches an existing one:** the Workflow substrate's `externalId` equals a
   CoCoCo substrate's `externalId`, so link it.
3. **Missing:** create the CoCoCo substrate.

The module never writes a substrate another integration owns. An item's
substrate is the Workflow substrate linked to the desired substrate of its
job's first component with an `ARTWORK` file. If none is linked, the item is
sent with `substrateCategoryId`, or without one. The run then logs it and
reports it under `notSent`, naming the job and the CoCoCo substrate. A
`sync_substrates` run stopped by its budget returns `more` and the next
`page`; run it again to carry on.

## After Workflow starts work

A motif is started once Workflow has production jobs for it; an item is
started once any of its motifs is. Status-based checks ("moved past its initial
state") are not built yet: Workflow's status values are still to be agreed
with Durst. Once work has started, Workflow owns it:

- **Artwork changes:** a new motif is added for the new file and the old one is
  marked through `motifStatus.replaced`. Without that value nothing is sent
  (see [`motifStatus`](#motifstatus)). A motif in production is never deleted.
- **Order cancelled in CoCoCo:** marked, not deleted (deleting an order cascades
  to its items and motifs). The order's `comment` gets a cancellation note and
  motifs not yet printed are marked through `motifStatus.cancelled`. An order
  taken out of cancellation keeps the note.
- **Order fields** (name and order number, the PO reference in `comment`, the
  customer and the invoice address) are not pushed once any item of the order
  has started.
- **Item fields** of a started item are not pushed, and a started item whose
  job left the order is not removed.

Each change not sent is logged and listed in the result's `notSent`, so the CLI
and the run history show it.

Before work has started, changes are pushed normally and a changed artwork file
replaces the motif.

## Recovery

The module's state is the record of what has been sent. If it is lost or
reset, run `rebuild_state` **before any push**:

- Orders and items are rebuilt from Workflow's print orders whose
  `externalId` is a CoCoCo order id. Orders that already have state are
  skipped before CoCoCo is read. Motifs are adopted by the next push.
- Customers are looked up through Workflow's frontend contact list, filtered by
  `externalId`. This is the only frontend call, and only contact ids and
  parent links are kept. A customer that cannot be found, or whose lookup
  fails, is **blocked**: push refuses to create it rather than risk a
  duplicate. Every `rebuild_state` retries the blocked customers. A customer
  blocked after an interrupted company create is unblocked when the lookup
  shows Workflow never got it, and the next push creates it.
- Contacts are matched by `externalId`. Addresses are matched by position:
  Workflow returns a company's addresses in the order they were sent. A
  mismatch is not detected or reported.
- The run stops at its budget with `stopped = true`. Customers it had not
  looked up yet are blocked and listed under `pending`. Run it again to carry
  on: what is rebuilt is skipped. Workflow orders whose `externalId` CoCoCo
  could not read are listed under `unresolved`, with the unmatched customers.

## Credentials and network access

- The device carries no authentication. The instance configuration holds
  `username`; the password is a write-only secret on the instance.
- Workflow returns a token for the login, which the module caches in its state
  and renews on 401.
- The platform must be able to reach `workflow_url`.

## Actions

| Action | Does |
| --- | --- |
| `push_orders` | The scheduled run, also by hand; `batch` sets a smaller page size. |
| `push_order` (`order`) | Sends one order now. |
| `preview_order` (`order`) | Builds and validates one order's Workflow bodies; writes nothing. |
| `sync_substrates` | Brings Workflow substrates into CoCoCo. |
| `create_production_jobs` (`order`) | Asks Workflow to create the production jobs of an order already sent. Explicit, never automatic. |
| `rebuild_state` | Reconstructs what was sent from Workflow; run again until it is not `stopped`. |
| `sync_status` | Shows the sweep position and linked substrates; does not call Workflow. |
| `dump_endpoint` (`path`, `query`) | One read-only GET against the Workflow v1 or v2 API (`/api/v1/…` or `/api/v2/…`; the frontend API is refused), lists cut to 20 items. |

`order` is a CoCoCo order id or order number.

## CLI plugin

The module bundles a `durst-workflow` plugin for the `cococo` CLI. Review
`plugins/durst-workflow`, then approve it once in your project:

```sh
cococo plugin approve durst-workflow
```

```sh
cococo durst-workflow instances                  # the Durst Workflow instances in this environment
cococo durst-workflow status
cococo durst-workflow preview ORD-1001           # the order line, its details, then any checks
cococo durst-workflow push ORD-1001
cococo durst-workflow substrates                 # sync_substrates
cococo durst-workflow get /api/v2/substrate-category/1
cococo durst-workflow run push_orders '{"batch":5}'
```

Each command takes an optional instance ID (`igi_…`) first. Without one, the
single Durst Workflow instance in the selected environment is used. `get` is
read-only and accepts only `/api/v1/` and `/api/v2/` paths. `preview` and
`push` print one line per order (`ORDER action (N writes)`, or
`ORDER FAILED: reason`), followed by its `validation:`, `not sent:` and
`skipped:` lines.

## Questions for Durst

Answers to these decide the remaining behaviour. Until then the module takes
the cautious option noted against each.

**Values only Durst can supply**

- The motif status values for "replaced" and "cancelled"
  (`motifStatus.replaced`, `motifStatus.cancelled`). Until set, the module only
  logs what it would have marked, and does not create a replacement motif
  beside one already in production.
- The order and item status values that mean work has started. Today only a
  motif's `productionJobIds` count as started.

**Server behaviour to confirm**

- Does `GET /api/v1/printOrders` return items and motifs nested, and does
  `GET /api/v1/printOrders/{id}` include each motif's `productionJobIds`?
- Does a company create (and update) return its addresses in the order sent?
  Address ids are matched by position.
- Does `PUT /api/v1/customers/companies/{id}` remove contacts or addresses
  missing from the body?
- Does `PUT /api/v1/printOrders/{id}` without `printOrderItems` leave the items
  alone?
- Can a nested print order create that fails with a 4xx have saved part of
  the order?
- Are empty arrays (contacts, addresses) accepted?
- Does `createProductionJobs` accept the empty body sent?
- Which timezone does `deliveryDate` use? It is sent as the first ten
  characters of the job's `dueAt` (else the order's required delivery date),
  the UTC calendar day.

**Choices to review**

- Customers are always sent as companies, never as individuals.
- Artwork is shared as file paths that Workflow can read (rewritten by
  `pathPrefixes`), not as signed download links.
- v1 is used for customers and print orders because v2 has no write
  endpoints for them; v1 cannot write custom field values, so CoCoCo ids
  travel in `externalId` and job and line numbers in the item `comment`.
- The frontend API is used only by `rebuild_state`, to find companies by
  `externalId`, since v2 has no customer search.

**Access**

- A Workflow test server and an account for the integration.
- May the Workflow OpenAPI documents be published in this repository?

## Development

```sh
cococo test --environment prod .            # offline Lua test suites
cococo check --environment prod --offline . # configuration checks against validation/
```

Offline checks skip the platform's integration compiler, which type-checks the
Lua. Run `cococo check` from a consuming stack with a platform endpoint to run
it too.

`validation/` holds the CoCoCo platform schema the offline checks use. The
Workflow OpenAPI documents in `documentation/` are local and are not
published; tests use small hand-written fixtures. There is no Workflow test
server yet; what only a server can confirm is listed under
[Questions for Durst](#questions-for-durst).

### Releases

Published integration releases are immutable. To change the integration:

1. Copy the newest `releases/v…` directory, and bump `version` in its
   `main.cococo`.
2. Add it to `main.cococo`:
   - append its label to `history.releases`;
   - add a `module` and `integration_definition` pair for it;
   - point `publishedVersionId`, the instance's `definitionId` and the
     `definition_id` output at it.
3. Tag the commit `v<version>`.

Release labels are never removed from `history.releases`: installed stacks
record that history and refuse a list that loses or reorders labels. Older
releases can be dropped from the repository, though. Stacks that installed
them keep their platform versions (the default `older = "retain"` policy), and
new installations start at `default_baseline`.

## License

Source-available under the [Business Source License 1.1](LICENSE), from
Triple C Labs GmbH (CoCoCo).

- **Anyone** may read, modify and test it in non-production use.
- **CoCoCo subscribers** may use it in production on the CoCoCo platform, for
  their own business.
- **Each release** becomes available under the Apache License 2.0 four years
  after it's published.

See [LICENSE](LICENSE) for the exact terms.
