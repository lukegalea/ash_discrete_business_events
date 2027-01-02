# Changelog

All notable changes to this package are recorded here. The package is
pre-1.0: a minor change can change behaviour, and every such change is
listed under **Changed** with what a dependent has to do.

## Unreleased

### Security

- Lock ash 3.43.2 and mint 1.12.2 for this repository's own builds, past their published advisories. The
  requirements in `mix.exs` are unchanged: a host takes the fixes in its own lock.
- **A host on ash 3.43 or later that pages or streams `:history` must set
  `config :ash, :keyset_signing_secret`** (a long random string, a different one per
  environment, the production one from the environment). `:history` sorts on the
  start of a version's period, which is not a public field. Since the fix for
  CVE-2026-147603, ash without a secret keeps such a value out of the keyset and
  refers to the record by `id` instead, and the versions of a record share their
  `id`: when a page ends on a record with more than one version, the next page (or
  the previous one, or the rest of a stream) is refused with "Invalid value
  provided as a keyset". If older versions are deleted between two pages, as a
  retention purge does, the next page can skip a version instead of being refused.
  Page links handed out before the secret is set stop working. Hosts that set the
  secret, read `:history` without `page:`, or stay on ash 3.42 are not affected.

### Fixed

- **A ledger row hashes the same whatever session wrote or verifies it.**
  The chain's digest casts timestamps to text, which follows the session's
  `DateStyle` (and `TimeZone`, for a `timestamptz` column), so a session
  with other settings could report an untouched row as `:altered`. The
  chain function and `VerifyChains` now pin the rendering settings, as
  `ash_events_chain` does. **Run `mix ash.codegen` and migrate**: the
  migration replaces the chain function and recreates its trigger. Rows
  written under Postgres's default `DateStyle` still verify. A row written
  under another one now reads as `:altered` in every session: run
  `mix bizev.verify_chains` before and after the upgrade and compare.
- **A VM that reads before it writes can read its own rows.** Reading a
  stored region, source, stream or event kind raised `cannot load ... as
  type Ash.Type.Atom` until a module naming it was loaded. Every read of a
  macro-built resource, `Adapters.Sync.landed_versions/2` and chain
  verification now first load the modules of the resource's application
  (`Vocabulary`, once per VM). Stored data still never creates an atom.
- **`mix bizev.verify_chains --resource MyApp.Ledger` works.** The name was
  turned into an atom that is not the module, before the application
  started. `--region` refuses a region the ledger holds no rows for, which
  printed `OK ... 0 checked`: a job that names a region before its first
  event now fails until there is one.
- **A rewritten event kind is a finding.** `VerifyChains` raised when a
  stored event kind or region was not an existing atom; it now reports the
  row with that value as a string.
- **A Bulk 2.0 query job that runs out of polls is no longer read as
  done.** After `max_polls` (default 120) `:in_progress` answers the
  adapter returns `{:error, :job_timeout}`; nothing is downloaded and
  nothing lands. `Adapters.Sync.run/1` returns
  `{:error, %Adapters.JobTimeout{landed:, batches:, cursor:, refused:}}`
  (new), carrying the cursor to park, as `BudgetExhausted` does. Polls
  wait with capped exponential backoff (`poll_backoff: {1_000, 30_000}`
  ms, no wait before the first poll) through an injectable `:sleep`.
- **The cursor no longer skips late commits.** A batch that caught up
  resumes from its largest `SystemModstamp` less the stream's new
  `lookback_seconds` (default 300) instead of strictly after it, so a row
  committed after the query's snapshot with a stamp at or below that
  maximum lands on the next run. The re-read overlap lands as identical
  no-ops. The cursor never moves back past a plain cursor the batch
  started from; batches cut by `limit:` still resume by keyset. An empty
  batch that follows a full one (the last batch held exactly `limit`
  rows) resumes from that keyset cursor's stamp less the lookback,
  rather than keeping the keyset cursor.
- **Phone digests are E.164.** `digest … normalize: :phone` writes
  `+<digits>`: the same number digests alike however it is spelled,
  a leading `Tel:`/`Phone:` label and extensions are dropped, and `(0)`
  inside an international number is removed. A number without a leading
  `+` takes its country code from the new
  `config :ash_discrete_business_events, :default_country_code` (default
  none); without one it is refused, never guessed. A value with no digits
  at all (`N/A`, `TBD`, `none`, `-`) still gives no digest and the row
  still maps.

### Added

- `AshDiscreteBusinessEvents.Info.resource_kind/1`: which
  `AshDiscreteBusinessEvents.Resources` macro built a resource, returned as
  the kind atom (`:source_record`, `:ledger` or `:mapping_version`), or `nil`
  for a resource not built by a macro, a module that is not a resource or not
  compiled, and anything that is not a module. Each macro defines
  `__ash_business_events_kind__/0` on the resource it builds; the ledger's
  simulation twin answers `:ledger`. (#33)
- **`initial_window` on a stream**: a condition (for Bulk 2.0 SOQL, such
  as `"CreatedDate = LAST_N_DAYS:730"`) ANDed into the query only during
  the first sync, while the stream has no cursor position, across that
  backfill's cut batches and runs (its cursor carries
  `"initial_window" => true` until a batch catches up). The batch that
  catches up always returns a position: when the window matched nothing,
  the query's start less `lookback_seconds`. Later syncs are incremental
  from the cursor and unwindowed, so a record outside the window lands
  when it is next edited. A re-sync from a `nil` cursor is windowed
  again and does not see deletions of records outside the window that
  had already landed; `Adapters.Sync.run/1` takes `initial_window: false`
  for a repair re-sync that must see them. The adapter must support the
  window (the new optional `Adapters.Adapter.supports_initial_window?/0`
  callback; `SalesforceBulk20` does), or the host does not compile. The
  `where` docs now say why a clock-relative `where` is not
  deterministic.
- **`merges true` on a stream** declares that its records can merge at
  the source. It implies `query_all` (the job runs as `queryAll`). The
  host does not compile unless its adapter exports `merged_into/2` and
  the adapter's new optional `Adapters.Adapter.stream_problems/1`
  callback finds nothing (`SalesforceBulk20`: the `select` names
  `MasterRecordId`, exactly so cased; without it a merge lands as a
  plain deletion), and `SalesforceBulk20` refuses a batch whose rows lack
  the `MasterRecordId` key before anything lands. Streams without the
  flag are unchecked and unchanged.
- `Adapters.Sync.run/1` takes `sync_run:` (a string or integer reference
  to the caller's sync-run record), stamps it on every landed version as
  `source_metadata["sync_run"]` and returns it in the summary.
  `Adapters.Sync.landed_versions/2` selects every version a run landed.
- A standard deletion marker: a version whose row the source reports as
  deleted (a `query_all` stream's row with `IsDeleted` `"true"`) carries
  `source_metadata["deleted"] = true`, so downstream code reads one
  marker instead of each source's field. Adapters report deletions
  through the new optional `Adapters.Adapter.deleted?/2` callback
  (`SalesforceBulk20.deleted?/2` reads `IsDeleted`).
- A standard merge marker: a deleted version whose row the source reports
  as merged into a survivor (Salesforce: a deleted row with a non-empty
  `MasterRecordId`) carries `source_metadata["merged_into"] = <survivor
  external id>` next to `"deleted" => true`; live and plainly deleted
  versions carry no such key. Adapters report it through the new optional
  `Adapters.Adapter.merged_into/2` callback
  (`SalesforceBulk20.merged_into/2` reads `MasterRecordId`). The raw
  payload is untouched. `StrictTransport` and the fixture corpus express
  merged rows (`IsDeleted` `"true"` with `MasterRecordId`).
- `lookback_seconds` on a stream (see Fixed).
- `Adapters.SalesforceBulk20.StrictTransport`: the strict Bulk 2.0
  fixture transport, now public, for hosts and connector packages to test
  streams with, so a host needs neither its own SOQL parser nor an Elixir
  twin of each stream's window. `stage/2` takes rows per object
  (`%{"Account" => rows, "Contact" => rows}`); each query is answered
  from the rows under its `FROM`. It evaluates the `WHERE` the adapter
  writes (comparisons, `null`, `LAST_N_DAYS` in a staged `time_zone:`,
  `NOT`, `AND`/`OR` with nested parentheses) and refuses what Salesforce
  refuses: an unknown sObject or field (`strict_fields: true`), a literal
  of the wrong type for its field (declared with `field_types:` or read
  off the rows), a datetime offset other than `Z` or `±hh:mm`, an escape
  SOQL does not define, and any condition it cannot evaluate. Strings
  compare case-insensitively, as in SOQL. The moduledoc lists every rule.
  A host that staged a list from the main branch wraps it in a map under
  the object its stream selects `FROM`.
- `Adapters.Sync.run/1` takes `adapter_opts:`, handed to the adapter on
  every batch (Bulk 2.0: `:max_polls`, `:poll_backoff`, `:sleep`).
- **`Retention.purge_ended_before(source_record, cutoff, opts)`**
  deletes the versions of one region (`region:`) whose period ended
  before `cutoff`, across every tenant of the table, in batches
  (`batch_size:`, default 1000) until a batch deletes nothing, and
  returns `{:ok, %{deleted: n, batches: b}}`. It never deletes an
  open-ended (current) version, and refuses a cutoff in the future
  (`ArgumentError`). It records a `:"retention.versions_purged"`
  tombstone in `ledger:` first when there is anything to delete; the
  tombstone means a purge to that cutoff started, not that it finished.
  Hosts schedule it (the README has an Oban cron worker). The
  `:source_record` macro declares the index it uses,
  `<table>_ended_versions_index`, built concurrently;
  `{:source_record, table: "..."}` names a table other than
  `source_records`.
- `Retention.purged_before(source_record, ledger, region)`: the latest
  cutoff a purge started to, or `nil`. `Mappings.Backfill.run/1` refuses
  a range whose `from` is `nil` or before it
  (`{:error, {:range_purged, %{from:, purged_before:}}}`): purged time
  cannot be backfilled, and `:at` and `:history` before the cutoff
  return only what survived.
- **A history read.** `SourceRecord.history(source, stream,
  external_id)` (the `:history` read action, with a code interface)
  returns every landed version of a record, sorted by `region`, then
  period (oldest first), then `id`, so each region's versions form one
  timeline; `%{region: region}` narrows it to one region's record. It
  runs through the Ash read pipeline, so the host's policies and tenancy
  narrow it as they narrow `:read`, `:by_identity` and `:at`; only the
  root query reads every period, while policy subqueries and loaded
  relationships answer at now. It takes keyset pagination (`page:`), and
  an explicit `as_of` is refused (`SourceRecord.HistoryAsOf`). Use it
  instead of querying the table.

### Changed — what dependents must know

- **Removed the BPMN trigger bridge.** Gone: `AshDiscreteBusinessEvents.Triggers`,
  `Triggers.Handler`, `Triggers.sweep/3` and the `:trigger_handler` config
  key. Nothing in the package called a handler except the ledger append
  hook, so a ledger append returns the same row as before and nothing else
  changes. To act on ledger events, read the ledger's `:feed` action with a
  cursor (an `AshBpmn.EventSource` adapter does this). `process_ref` is
  unchanged.
- **The raw table is no longer partitioned** (the partitioning was never
  released: no tag contains it). Removed: `Retention.Migration` and its
  partition SQL, `Retention.ensure_partitions!/3`,
  `Retention.ensure_partition!/2,3`, the DEFAULT partition's exclusion
  helpers, and `Retention.purge_before/3` with its
  `:"retention.partition_purged"` tombstone; use
  `Retention.purge_ended_before/3`. Partitioning by `fetched_at` put
  `fetched_at` into the primary key and enforced the identity only per
  partition, so neither kept two versions of a record from overlapping,
  and dropping a month deleted the current version of records first seen
  in it. A host that partitioned its table from `main` rebuilds the plain
  table its codegen snapshot describes, in a migration of its own. Every
  host runs `mix ash.codegen` for the new index. A test database migrated
  from the removed partition migrations keeps its partitioned table
  until it is dropped and recreated (`mix ecto.drop`, then migrate).
- `Sync.run/1` refuses a run-wide `:region` outside the source's
  allowed regions (`ArgumentError`) instead of landing rows in a region
  the source does not declare.
- **Phone digests change for these inputs** (email and `:none` digests
  are unchanged, and so is a number already written as `+<country code>`
  with only spaces, `-`, `.`, `(`, `)`, `/` between the digits, such as
  `+1 (555) 010-0199`; a value with no digits at all still gives no
  digest):
  - a number without a leading `+` (`416-555-0199`, `1-416-555-0199`,
    an integer) used to digest its bare digits; it now digests as
    `+<default_country_code><national number>`, or is **refused** when no
    `:default_country_code` is configured. The trunk prefix is dropped
    first: a leading `1` before ten digits for country code 1, nothing
    for `39`, one leading `0` otherwise;
  - a leading label of letters, spaces and `.` ending in `:` (`Tel: `,
    `Phone: `, `Tel.: `) is dropped; the rest is read as above;
  - extension digits (`x12`, `ext. 12`, `#12`, `;ext=12`, `,12`: the
    number ends at the first letter, `#`, `;` or `,`) are no longer
    appended;
  - `(0)` inside an international number (`+44 (0)20 7946 0000`) is
    removed;
  - values whose digits cannot be read as one number are refused (they
    used to digest their digits): no digits before the first letter
    (`x12`, `Tel 416-555-0199` without a colon), a `+` that is not the
    first character, characters other than ASCII digits, spaces, `-`,
    `.`, `(`, `)`, `/`, a `00`/`011` dialling prefix on a national
    number, a country code 1 number without exactly ten national digits,
    and numbers outside 7–15 digits.

  Stored phone digests of those inputs no longer match new ones: plan a
  re-digest (re-run the mapping over history with
  `Mappings.Backfill`). Another implementation of the digest contract
  must adopt the same rules to keep comparing equal.
- **Every Bulk 2.0 poll is counted against `rate_budget`.** A batch now
  costs `1 + polls + downloads` calls (at least 3) instead of 2; a source
  with a tight `rate_budget` affords fewer batches.
- **The persisted cursor is `lookback_seconds` behind the largest
  stamp.** A caught-up `summary.cursor` is now, by default, five minutes
  before the largest `SystemModstamp` landed, and each run re-reads that
  window (an extra API cost of the rows in it, no extra writes). Set
  `lookback_seconds 0` on a stream for the previous behaviour.
- `Fixtures.StrictBulk20` (test support, not shipped) is replaced by
  `Adapters.SalesforceBulk20.StrictTransport`.
