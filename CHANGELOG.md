# Changelog

All notable changes to this package are recorded here. The package is
pre-1.0: a minor change can change behaviour, and every such change is
listed under **Changed** with what a dependent has to do.

## Unreleased

### Fixed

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
- `Retention.ensure_partition!/2` can create a month whose rows already
  sit in the DEFAULT partition (it moves them, in one transaction), and no
  longer swallows errors.

### Added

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
  from the rows under its `FROM`, and an object with nothing staged is
  refused as Salesforce refuses an unknown sObject (`{:error,
  {:job_create_failed, 400, [%{"errorCode" => "INVALID_TYPE", …}]}}`).
  `strict_fields: true` (with `fields:` for an object staged with no
  rows) refuses a selected, filtered or ordered field the staged rows do
  not have, in Salesforce's shape (`"INVALID_FIELD"`, `No such column
  …`). It honours the cursor and keyset conditions; `WHERE` comparisons
  (`=`, `!=`, `<`, `<=`, `>`, `>=` against strings, numbers, dates,
  datetimes, booleans and `null`), `NOT`, and `AND`/`OR` with nested
  parentheses (mixing them at one level is refused, as in SOQL);
  `Field = LAST_N_DAYS:n` against the staged `today:` date (refused
  without one: the clock is never read); registered predicates
  (`conditions:`); `query` versus `queryAll`, order, `LIMIT`, field
  projection, result pages (`page_size:`) and jobs in progress
  (`polls_before_complete:`). Any other condition is refused, never
  ignored. A host that staged a list from the main branch wraps it in a
  map under the object its stream selects `FROM`.
- `Adapters.Sync.run/1` takes `adapter_opts:`, handed to the adapter on
  every batch (Bulk 2.0: `:max_polls`, `:poll_backoff`, `:sleep`).
- Partition maintenance: `Retention.ensure_partitions!(repo, table,
  months_ahead: n)` keeps the current month and the next `n` months
  partitioned (a plain function to schedule, e.g. from an Oban cron
  worker), `Retention.ensure_partition!/3`, and
  `Retention.Migration.partition_by_month_sql/2`, the SQL that converts
  the codegen-created SourceRecord table into the monthly-partitioned one
  without a hand-copied column list (copy it into a migration; see
  below). The DEFAULT partition now carries the identity exclusion every
  month partition carries (`Retention.Migration.default_exclusion_sql/1`
  adds it to an existing table). The conversion locks the plain table
  `ACCESS EXCLUSIVE` before it reads a row, so no landing during the
  migration is lost (keep the migration in its DDL transaction).
  `ensure_partitions!/3` and `ensure_partition!/2,3` take a
  transaction-level advisory lock keyed on the table, so cron runs on
  several nodes serialize.
- `Retention.Migration.drop_default_exclusion/1` and
  `drop_default_exclusion_sql/1`: the `down` of a migration that added
  the DEFAULT partition's identity exclusion; idempotent. The
  `Retention.Migration` docs now say to copy the `*_sql` statements into
  a migration rather than call the package from it: a migration is
  history, and a call would run whatever a later package version
  returns. They also say why `mix ash.codegen` cannot write the
  partitioning: Postgres refuses the temporal primary key and the
  identity exclusion on a table partitioned by `fetched_at`, which
  neither includes, and cannot partition a table in place.
- **A history read.** `SourceRecord.history(source, stream,
  external_id)` (the `:history` read action, with a code interface)
  returns every landed version of a record, oldest period first;
  `%{region: region}` narrows it to one region's record. It runs through
  the Ash read pipeline, so the host's policies and tenancy narrow it as
  they narrow `:read`, `:by_identity` and `:at`. Use it instead of
  querying the table.

### Changed — what dependents must know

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

### Removed

- **The per-stream `region_resolver`**, added earlier in this unreleased
  cycle, is gone before any release: it was never in a tagged version. A
  resolver is declared on the source, as before, and decides every
  stream's records; `regions` without one fail compilation.
  `Dsl.Source.region_resolver/2` is removed with it. A host that tried
  the stream option from the main branch moves the resolver to its
  source (or a source of its own).
