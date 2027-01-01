<!-- SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events> -->
<!-- SPDX-License-Identifier: MIT -->

# Usage rules

Rules for working with `ash_discrete_business_events`, maintained for
[`usage_rules`](https://hex.pm/packages/usage_rules) sync. The package
contract below is binding on every change — in this repository and in
consumers. (Grows with each slice; what is here is already binding.)

## What the package is

The canonical discrete business-event ledger: `SourceRecord` raw landing
with temporal version history (BIZEV-3), the dedicated locked-and-chained
event ledger with per-region commit-order sequences and its simulation
twin (BIZEV-4, BIZEV-10), mappings-as-data with per-row provenance
(BIZEV-5), job-granular lineage (BIZEV-6), the Salesforce Bulk 2.0
adapter and fixture corpus (BIZEV-7), temporal projections over the
ledger (BIZEV-8), corrections as superseding events (BIZEV-9), raw-layer
retention and erasure (BIZEV-12) and the `process_ref` pointer (BIZEV-13)
— the land → map → ledger boundary external SaaS history enters the
platform through.

## What it never does — do not make it

- **Never hand-roll validity bookkeeping.** Any new `valid_from`/
  `valid_until` columns on BIZEV resources are a design error (design §4).
  `SourceRecord`'s validity is the temporal extension's `valid_at` period
  (`strategy :context`); the ledger is create-only and forbidden-by-mandate
  from being temporal at all. Corrections are NEW ledger rows via
  `supersedes_event_id` — never rewrites, never validity ranges.
  `docs/REVIEW.md` rejects this on sight.
- **Never merge regions silently.** Chains, advisory locks, sequences and
  cursors are per-region, structurally (§6). A global chain or global
  cursor is a silent merge — the partition is the honesty. Consumer reads
  require a region; the one gated exception (`cross_region_read`) writes
  a disclosure row per queried region before scanning. Delivery
  idempotency is per region too — same delivery_key, different region,
  two rows.
- **Never write the ledger except through `record`.** Update/destroy
  actions do not exist and the immutability trigger refuses them at the
  database; the stock AshEvents create is removed. Correct a wrong entry
  by recording a new one with `supersedes_event_id`.
- **Never put cursors in job args.** Cursors are data: on SourceRecord
  rows and sync-run records (§2.3). `reset_cursor` is an explicit
  action; wrong-cursor conditions are operator actions, never silent
  rewinds. A reset is a visible historical event (the temporal split),
  never an erasure.
- **Never treat external ids as identities.** Subject/actor rows carry
  descriptors (`type`, `external_id`, `stream`/`display`) — linking to
  internal entities is projection/entity-resolution work, never done at
  land (ADR 0017). The SourceRecord's `external_id` is
  an idempotency key inside the identity tuple, not a join key.
- **Never ship a concrete resource module for hosts to adopt.** The
  resources are resource macros (`use AshDiscreteBusinessEvents.Resources,
  :source_record` / `{:ledger, opts}`) so hosts instantiate them on their
  own base and their policies apply natively (§1.1).
- To ask which macro built a resource, call
  `AshDiscreteBusinessEvents.Info.resource_kind/1`: it returns `:source_record`,
  `:ledger` or `:mapping_version`, or `nil` for a resource not built by a
  macro, a module that is not a resource, or one that is not compiled. It
  never raises. Do not keep a separate list of modules.
- **Never emit per-row lineage.** Lineage is at job granularity — the sync
  run or webhook batch is the unit (§3). The run-id derivation is
  exported and shared by construction, and the leak rule (no actor,
  tenant, customer or filter values in emitted events) is a mechanized
  acceptance test.
- **Never silently degrade on budget exhaustion.** Rate budgets are
  surfaced data; exhaustion is a visible FAIL — the feed pauses, it does
  not degrade (§7).
- **Never let simulated events touch real consumption.** The twin is a
  separate module and table (§5.6); sim rows are unmistakable by shape
  (`simulated: true` + `simulation_run`). Projectors, rebuilders, cursors
  and chains bind to the module — no query-filter discipline to forget.

## Working with the raw layer (BIZEV-3)

- Instantiate `SourceRecord` via the resource macro on YOUR base — never
  adopt a concrete module; the macro is what lets your policies govern
  the land and read actions (§1.1).
- Land through `land/1` only. It is the typed boundary: admission
  (refuse-until-tagged, tag must admit into the target region) and,
  later, ownership/tenancy/lineage attach here. No staging-table side
  doors.
- Landing is idempotent — re-running a sync is safe: identical content
  (payload AND cursor) is a no-op; changed content opens a new period.
  Never write an upsert-refresh-in-place path beside it; that is the
  exact defect ADR 0049 names.
- The land decision compares the version valid **at `fetched_at`** — a
  late duplicate of already-observed content is a no-op. Landings whose
  `fetched_at` precedes an identity's known history are refused with
  `SourceRecord.BackdatedLanding` (taps deliver in cursor order). Late
  arrivals and restated history are handled downstream, as superseding
  ledger events (BIZEV-9) — never by forcing a backdated landing.
- Residency is fixed at admission. Content changes re-open periods;
  they do not re-litigate the tag.
- As-of questions go through `at/5` (index-backed containment), never
  by re-reading and filtering in the consumer.
- A record's version history goes through `history/3,4,5` (the `:history`
  read: `source`, `stream`, `external_id`, optional `region` in the
  params map; sorted by region, then period oldest first, then id;
  keyset pagination with `page:`). Never query the table directly for
  it: the read carries your policies and tenancy, a raw query does not.
  Policy subqueries and loaded relationships answer at now. Never pass
  it an `as_of`: it is refused (`SourceRecord.HistoryAsOf`); read one
  instant with `at/5`.
- Paging or streaming `history` on ash 3.43 or later needs
  `config :ash, :keyset_signing_secret` in the host, in every environment that
  does it, tests included. Without it, "Invalid value provided as a keyset"
  refuses the page after one that ends on a record with more than one version.
  A read with no `page:` needs no secret.
- Identity attributes must be globally unique across concurrent tests —
  two tests landing the same external id deadlock on the exclusion
  constraint's row locks (the ash:testing deadlock rule).
- The raw table is a plain table that `mix ash.codegen` creates and
  changes from the resource. Never partition it (it would break the
  temporal primary key and the identity exclusion; see
  [Retention and erasure](docs/guides/retention.md)), and never hand-write its migrations.

## Working with the ledger (BIZEV-4)

- Record through `record/1` only. `sequence` order is commit order per
  region because the record path takes the advisory lock before insert —
  never add a write path that skips the lock, and never consume the feed
  on anything but `sequence` (`feed/2` resumes after a high-water mark).
- `action_type` is the substrate's replay routing, derived from the
  consumer's action of the kind's name (create/update) — not caller
  input. `action` carries the event kind; projectors match
  `project "kind"` (the atom form).
- The immutability trigger is part of the contract: TRUNCATE stays
  allowed (a reset is conspicuous; one altered row is not), and the
  chain is what detects quiet edits — run `mix bizev.verify_chains`
  after any load/backfill that disabled triggers
  (`--resource MyApp.Ledger`, optionally `--region us`, `--json`).
- A stored event kind, region, source or stream is read back as an atom,
  and stored data never creates one. The macros load the application's
  modules before a read, so anything your code names is readable from a
  fresh VM. Keep naming a retired event kind somewhere in the code while
  its rows exist, or reading them raises. Never answer that error with
  `String.to_atom/1`.
- The primary read (`:read`) is machinery-only (AshEvents' replay scans
  through it); consumers use the region-scoped reads.
- Correct a recorded fact by recording a new event whose
  `supersedes_event_id` points at the current truth for that subject and
  instant (BIZEV-9). `Ledger.Corrections` is the truth-point register:
  same point + same data folds away, same point + different data is a
  superseding event. Never re-record identical content to "refresh" it.

## Working with lineage (BIZEV-6)

- Emit through `Lineage.run/3` (START, COMPLETE, FAIL on raise) around
  the whole batch — one sync run or webhook batch is one job. Never
  register the AshOpenLineage notifier on a BIZEV resource.
- Name jobs and datasets through `Lineage` (`job/2`, `raw_dataset/2`,
  `ledger_dataset/1`, `rules_dataset/2`) — never hand-build the strings.
- Operational runs use `Lineage.run_id(:operational)` (the host
  correlation id); replays and backfills use the content-derived
  `Lineage.run_id(%{purpose:, ledger_range:, mapping_versions:})`.
- Stream ranges go out as facet counts (`:counts`), never boundary
  values; actor, tenant, customer and filter values never go out at all.
- Parent run ids cross process boundaries as data:
  `RunContext.put_parent/2` (string key in Oban args),
  `RunContext.enter_from_args/2` at worker entry, `RunContext.fan_out/3`
  for Task fan-outs. Host correlation scope is wired with
  `config :ash_discrete_business_events, :scope_establisher, {mod, fun}`
  (arity 2: `(parent_id, fun)`).

## Working with adapters (BIZEV-7)

- A source's `adapter` must implement every `Adapters.Adapter` callback
  or the host does not compile; one `auth` edge per source.
- Run syncs through `Adapters.Sync.run/1` with the cursor read from your
  sync-run record, and persist the returned `cursor`. Budget exhaustion
  returns `{:error, %Adapters.BudgetExhausted{landed:, cursor:, refused:}}`
  — the job fails visibly and the feed pauses at that cursor.
- A source-side job still in progress when the adapter's poll limit runs
  out returns `{:error, %Adapters.JobTimeout{landed:, cursor:, refused:}}`
  — never a download of an unfinished job. Park the cursor it carries.
  Bulk 2.0 polls back off exponentially (`:max_polls`, `:poll_backoff`,
  `:sleep` through `Sync.run/1`'s `:adapter_opts`; inject `sleep:` in
  tests), and every poll counts against the `rate_budget`.
- Persist the cursor map exactly as returned; never rebuild it from one
  field. It may carry `Id` as well as `SystemModstamp` (see below).
- Pass `sync_run:` (your sync-run record's id, a string or an integer)
  to stamp every version the run lands with
  `source_metadata["sync_run"]`, and select them with
  `Sync.landed_versions(source_record, sync_run)` (every version that
  run landed, superseded ones included; it reads the table directly,
  outside the resource's policies). Never select a run's versions by
  `fetched_at`.
- Tokens come from the configured `Adapters.AuthProvider`; a connection
  id is never an action argument. CI runs adapters against fixture
  transports, never a live org.

## Reading Salesforce Bulk 2.0

- **Result CSV** is parsed by `Adapters.SalesforceBulk20.CSV` (RFC 4180:
  quoted fields hold commas, doubled quotes and CRLF/LF line breaks; it
  parses incrementally, so a chunk boundary may fall anywhere). A
  transport of your own parses with it too — never split on commas or
  lines. Malformed CSV fails the batch.
- **The cursor never cuts a tie.** The query orders by
  `SystemModstamp, Id`. A batch cut by `limit:` resumes with a keyset
  cursor `%{"SystemModstamp" => t, "Id" => last_id}`, which queries
  `SystemModstamp > t OR (SystemModstamp = t AND Id > last_id)`, so the
  rest of a tie, however large, comes in the next batch. A batch that is
  not cut landed everything up to its largest stamp, so it resumes
  from that stamp alone, less the stream's `lookback_seconds` (default
  300): a row committed late, stamped at or below the largest stamp a
  job returned, is read by the next run, and the re-read overlap lands
  as identical no-ops. An empty batch after a full one (the last batch
  held exactly `limit` rows) resumes the same way, from the keyset
  cursor's stamp less the lookback. Set `lookback_seconds` above the
  source's longest commit delay; never `0` unless the source commits in
  stamp order. The
  stream's `select` must include `Id` and `SystemModstamp`; a row without
  them fails the batch before anything lands.
- **Datetime cursors are unquoted SOQL literals**, UTC, millisecond
  precision (`SystemModstamp > 2026-01-04T11:31:15.000Z`) — SOQL refuses
  a quoted datetime. A cursor value that is not a datetime is written as
  a quoted, escaped string.
- **`where` on a stream** is a static SOQL condition, combined as
  `WHERE (<where>) AND (<cursor condition>)`. It is TRUSTED SOURCE CODE,
  spliced into the query verbatim: write it in the DSL, never build it
  from user input or runtime values. The `select` itself carries no
  WHERE. It applies to every sync, so never make it relative to the
  clock (`LAST_N_DAYS`, `TODAY`): a sliding filter stops reading a record
  that ages out (its later edits never land) and makes what a stream
  holds depend on when each run happened.
- **`initial_window` on a stream** bounds the first sync instead
  (`initial_window "CreatedDate = LAST_N_DAYS:730"`): ANDed in after
  `where` while the stream has no cursor position, for every batch of
  that backfill across runs (the cursor carries `"initial_window" =>
  true` until a batch catches up), then never again: later syncs follow
  the cursor alone, so an old record lands when it is next edited. The
  batch that catches up always returns a position (an empty backfill:
  the query's start less `lookback_seconds`). Persist the cursor as
  returned. The adapter must support it (`supports_initial_window?/0`),
  or the host does not compile.
- A `nil` cursor is a first sync again, so it is windowed: it does not
  see records outside the window, and one that had already landed and
  was deleted since keeps its last landed version. A repair re-sync that
  must see everything passes `initial_window: false` to `Sync.run/1`.
- **Rows land exactly as fetched.** There is no per-stream rewrite
  before landing: normalise values in a mapping (`map … type:`,
  `decode`, `digest … normalize:`), so the raw layer stays raw and
  changing a normalisation re-runs a mapping instead of re-versioning
  every row.
- **Test streams against `Adapters.SalesforceBulk20.StrictTransport`**
  (`stage(%{"Account" => rows}, opts)`, `transport: StrictTransport`),
  never a transport of your own, and never your own SOQL parser or
  Elixir copy of a window. It answers the adapter's SOQL as an org
  would and refuses what an org refuses; what it evaluates, the options
  (`today:`, `time_zone:`, `field_types:`, `strict_fields:`,
  `conditions:`, …) and every refusal are listed once, in [its
  moduledoc](https://github.com/lukegalea/ash_discrete_business_events/blob/HEAD/lib/ash_discrete_business_events/adapters/salesforce_bulk20/strict_transport.ex).

## Region per record

- A source is one region (`region`) unless it declares a
  `region_resolver {Module, :function, args}`: `Sync` then calls
  `apply(Module, :function, [raw_row | args])` for every row before its
  batch lands. `{:ok, region}` must name `region` or one of the source's
  `regions`; the row lands there, tagged with that region's name.
- A row whose resolver returns `{:error, reason}` or anything else, or
  names a region the source does not allow, is **refused**: it lands
  nowhere (never under a default) and is reported in the summary's
  `refused` (`%{external_id:, reason:}`). The cursor moves past it, so
  act on `refused`: fix the data or the resolver, then resync from an
  earlier cursor. A resolver that raises fails the run before its batch
  lands.
- The resolver is code, not data: the function lives in your
  application. With a resolver, `Sync.run/1` refuses `:region` and
  `:residency_tag`; without one, a `:region` other than the source's
  allowed regions is refused. `regions` without a resolver is a compile
  error. Without a resolver nothing changes: every row lands in `region`.

## Working with projections (BIZEV-8)

- Declare projectors with `use AshDiscreteBusinessEvents.Projections`
  (`name:`, `event_log:`, `projection_resource:`) and drain them with
  the projector's `drain/2` — the package-owned, per-region drain over
  `feed`. Never run the engine's Server over the ledger: it scans by
  global id, a silent cross-region merge.
- `project "kind"` matches the ledger's `action` (the event kind's atom
  form); the handler sees the whole ledger row.
- Declare `temporal` on the projection resource to get periods: the
  drain writes `as_of event.occurred_at`, so late arrivals and
  corrections reopen history at truth time.

## Working with the simulation twin (BIZEV-10)

- Simulated events are recorded on `<Ledger>.SimulationEvent`, whose
  `record` requires a `simulation_run` label — never on the real ledger.
- Drain a simulation through the projector's `drain_simulation/3` (or
  `Projections.Drain.simulation/4`); its checkpoints are keyed
  `sim:<name>.<region>:<run>`. Never give a real projector a name that
  starts with `sim:` — the prefix is reserved by convention and nothing
  refuses it.
- Any surface listing event history labels simulated runs; read them
  with `AshDiscreteBusinessEvents.simulation_runs/1,2` (the second
  argument is the read's options — a multitenant twin needs `tenant:`).
- A ledger on your own base should pass that base as
  `simulation_base: {MyBase, use_opts}`, so the twin gets your tenancy,
  changes and policies too. `use_opts` must bring both
  `AshEvents.EventLog` and `AshDiscreteBusinessEvents.Ledger.Extension`;
  the twin refuses to compile otherwise. Without the option the twin is
  a bare resource with no policies of yours.
- A projector draining the twin can declare `simulation_projection: true`
  on `use AshDiscreteBusinessEvents.Projections`. Its projection
  resource's `grain_fields` must then include `:simulation_run`, and the
  resource must carry the attribute (the projector refuses to compile
  otherwise), so two runs give two projection rows instead of
  overwriting each other — the checkpoints are already per run. A
  simulation projection drains the twin only (its `drain/2` raises), and
  `drain_simulation/3` checks that the grain fn returns the event's
  `simulation_run` before processing a batch.

## Common random numbers (simulation identity)

- Call `Simulation.Identity.seed/1` and `draw/1` with exactly
  `subject:`, `random_stream_id:` and `replication_id:` — the seed is a
  pure function of those three keys and stable across releases.
- The candidate is never an input: compared candidates draw the same
  numbers for the same subject, stream and replication.
- The stream id is mandatory — nothing defaults `random_stream_id`.
- An outcome that depends on the plan goes through
  `Simulation.Outcome.simulate/3`: a module with `streams/0` and
  `outcome/2` (features plus one draw per stream). The features reach
  the model, never the seed, so two plans differing in one assignment
  read the same numbers. The model must be pure; `simulate/3` refuses a
  `candidate_id` option, features that are not a map and a model with no
  or duplicate streams.

## Retention & erasure (BIZEV-12)

- Purge old history with `Retention.purge_ended_before(resource, cutoff,
  ledger: ..., region: ...)` (`batch_size:` default 1000). It deletes
  the region's versions whose period ended before `cutoff`, in every
  tenant of the table, in batches of short statements, and never an
  open-ended (current) version. The cutoff must be in the past (a
  future one raises). It records a `:"retention.versions_purged"`
  tombstone first when there is anything to delete; the tombstone means
  a purge to that cutoff started, not that it finished. Schedule it
  yourself (an Oban cron worker), outside a transaction, from trusted
  code: it is SQL, so no policy runs.
- Purged history is lost, not hidden: `:at` and `:history` before the
  cutoff return only what survived, and `Mappings.Backfill` refuses a
  range that starts before `Retention.purged_before/3`.
- After upgrading, run `mix ash.codegen`: the `:source_record` macro
  declares the index the purge needs (`<table>_ended_versions_index`,
  built concurrently). A table other than `source_records` is named to
  the macro: `{:source_record, table: "raw_records"}`.
- Erase a subject with `Retention.erase_subject/4,5`: the
  `:"retention.subject_erased"` tombstone is recorded first, then the
  raw rows are deleted. Erasure is local — the next sync re-lands the
  subject's current state as new history.
- Never put payload values in a tombstone.
- A multitenant or owned ledger passes `record_opts:` (`tenant:`,
  `actor:`, `authorize?:`) and `context:` to either function. A host
  whose erasure is its own builds the same tombstone with
  `Retention.tombstone/5` and records it through its ledger's `record`.

## Reacting to ledger events (BIZEV-13)

- React to ledger events by reading `:feed` with a cursor (an
  `AshBpmn.EventSource` adapter over the ledger's `:feed` read). Do not add
  listeners to the ledger.
- Process correlation rides the row's `process_ref`, set from the
  mapping's `process_key` (a payload path) or by the caller.

## Deleted and archived rows (Bulk 2.0)

- A plain `query` returns neither deleted rows nor archived activity
  records. `query_all true` on a stream runs its job as `queryAll`; the
  default stays `query`. Only set it where deleted or archived rows are
  wanted.
- A deleted row lands as a **new version** of its source record, with the
  source's own flag (`"IsDeleted" => "true"`) in its raw payload and the
  standard marker `source_metadata["deleted"] = true` on that version.
  Downstream code that asks "is this version a deletion?" reads
  `source_metadata["deleted"]`, never a source's field name; live
  versions carry no `"deleted"` key. An adapter reports deletions through
  the optional `deleted?/2` callback. It is never a hard delete and the
  adapter writes no tombstone: earlier versions stay readable as-of, and
  a mapping decides what the deletion means (for example
  `decode :record_state, from: "IsDeleted", cases: %{"true" => "deleted",
  "false" => "live"}`).
- A source that merges duplicates deletes the losing record and names the
  survivor (Salesforce: `MasterRecordId`, landed through `query_all`). Add
  `MasterRecordId` to the `select`: the deleted version then also carries
  `source_metadata["merged_into"] = "<survivor external id>"`, next to
  `"deleted" => true`. Downstream code that asks "deleted because merged
  into X?" reads `source_metadata["merged_into"]`, never the source's
  field. A plain deletion carries only `"deleted"`; live and restored
  versions carry neither; an empty `MasterRecordId` is a plain deletion.
  An adapter reports merges through the optional `merged_into/2` callback,
  consulted only for rows `deleted?/2` reports deleted.
- The stream's `select` MUST include `IsDeleted`. A `query_all` stream
  whose rows carry no `IsDeleted` fails the sync visibly before anything
  lands — never land a deleted row that looks live.
- An object that can merge (Account, Contact, Lead, …: the host's call)
  gets `merges true` on its stream. It implies `query_all`, and the host
  does not compile unless the `select` names `MasterRecordId`, exactly so
  cased; a batch whose rows lack the `MasterRecordId` key is refused
  before anything lands — without the field a merge lands as a plain
  deletion. Leave the flag off for objects that cannot merge; nothing is
  checked for them. Adapters check their own merge field through the
  optional `stream_problems/1` callback.
- Switching an existing stream to `query_all` leaves landed rows alone
  and keeps the cursor, so only deletions after the cursor appear. To
  pick up earlier ones, reset the cursor deliberately (`reset_cursor`).

## Working with the DSL

- Sources and mappings are declared on a host module
  (`use AshDiscreteBusinessEvents, domains: [...]`); read them back
  through `AshDiscreteBusinessEvents.Info` — never by grepping the host
  module or re-parsing source.
- The DSL vocabulary is closed and schema-verified: an unknown option is
  a compile error. Extend it by amending the schema and citing the design
  section — never by accepting `:any`-typed escape hatches.
- Mapping targets named like direct personal data (`email`, `phone`,
  `ssn`, `tax_id`, … — the list is in `Transformers.VerifyMappings`) are
  refused at compile time. Keep PII in the raw layer and name the gap
  with `unmapped_because`. The guard catches obvious names only; it is
  not a PII classifier.
- The one exception is the keyed `digest` operator: a personal-data name
  plus `_digest` (`email_digest`) is accepted only when its value comes
  from `digest`; a plain copy under that name is refused. `digest` itself
  writes only to a target ending in `_digest`.
- `digest :x_digest, from: "Path", normalize: :email | :phone | :none`
  writes the lowercase hex HMAC-SHA256 of the normalised value (`:email`:
  trim, lowercase; `:phone`: E.164, `+<digits>`, extensions dropped).
  A nil or blank value writes nothing, and so does a phone value with no
  digits at all (`N/A`, `TBD`, `none`, `-`): no match key, and the row
  still maps.
- Phone values: a leading label ending in a colon (`Tel: `, `Phone: `) is
  dropped; the number ends at the first letter, `#`, `;` or `,`. A number
  without a leading `+` needs
  `config :ash_discrete_business_events, :default_country_code, "1"`;
  without it the number is refused, never guessed. Set the default only
  when every national number of the source really is from that country.
  A value whose digits cannot be read as one number is refused: no digits
  before the first letter (`x12`, `Tel 416…` without a colon), `00`/`011`
  dialling prefixes, characters other than ASCII digits, spaces,
  `- . ( ) /` and one leading `+`, a `+1` number without ten national
  digits, fewer than 7 or more than 15 digits. Refusals fail the mapping
  run and never echo the value. Do not clean placeholders out of the raw
  layer to dodge a refusal: placeholders already digest to nothing.
- The phone contract vectors (secret `String.duplicate("k", 32)`):
  - `+1 416 555 0199`, `+1 416 555 0199 ext. 12`, `+1-416-555-0199;ext=12`,
    `Phone: +1 416 555 0199`, and with default `"1"` also `416-555-0199`,
    `1-416-555-0199`, `416.555.0199 x12`, `Tel: 416-555-0199` →
    `+14165550199`, digest `a65dced4a97c1b0a4cd2298d8d92952a6083e48746549b665f7c3a03702544c0`;
  - `+44 (0)20 7946 0000`, and with default `"44"` `020 7946 0000` →
    `+442079460000`, digest `290cd181a149eb35649a39089f65cdcb82438248a6c643ca0d1acd18158e6521`;
  - `N/A`, `TBD`, `none`, `-` → no digest (`nil`), any default;
  - `416-555-0199` with no default, `Tel 416-555-0199`, `x12` → refused.
- The digest secret is a host
  `{module, function, args}` in
  `config :ash_discrete_business_events, :digest_secret` and nowhere else
  (no `secret:` option; a stored artifact carrying one fails validation —
  mapping versions are data and must not choose a function to run). It
  returns at least 32 bytes and is called each time — never compiled in,
  never cached, never put on an artifact. A missing or short secret fails
  the run; never add an unkeyed fallback. Rotating the secret changes every
  digest. Same contract as `ash_mdm`, so digests compare equal across the
  two (test vectors are in `test/digest_test.exs`).
- `region` is required on every source (§6). A source without a region
  has no honest place to land. Further `regions` need a
  `region_resolver`.

## Status

BIZEV-2 froze the contracts; BIZEV-3 delivered the raw layer; BIZEV-4
the ledger; BIZEV-5 the mapping engine — the closed operator vocabulary,
content-hashed `MappingVersion` artifacts (draft → validate → activate),
the pure apply path, and the classifier seam; BIZEV-6 lineage; BIZEV-7
the Salesforce vertical and fixture corpus; BIZEV-8 projections;
BIZEV-9 corrections; BIZEV-10 the simulation twin's isolation contract;
BIZEV-12 retention and erasure; BIZEV-13 the `process_ref` pointer.
The row shapes are pinned
by the fixture-pinned contract tests in `test/` — amending them requires
amending those tests and citing the design section that motivates the
amendment.
