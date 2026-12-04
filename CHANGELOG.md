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
  started from; batches cut by `limit:` still resume by keyset.
- **Phone digests are E.164.** `digest … normalize: :phone` writes
  `+<digits>`: the same number digests alike however it is spelled,
  extensions are dropped, and `(0)` inside an international number is
  removed. A number without a leading `+` takes its country code from the
  new `config :ash_discrete_business_events, :default_country_code`
  (default none); without one it is refused, never guessed.
- `Retention.ensure_partition!/2` can create a month whose rows already
  sit in the DEFAULT partition (it moves them, in one transaction), and no
  longer swallows errors.

### Added

- `Adapters.Sync.run/1` takes `sync_run:` (a string or integer reference
  to the caller's sync-run record), stamps it on every landed version as
  `source_metadata["sync_run"]` and returns it in the summary.
  `Adapters.Sync.landed_versions/2` selects every version a run landed.
- `normalize {M, f, a}` on a stream: each row is rewritten before it
  lands; a row the normaliser refuses is reported in `refused`
  (`{:normalize_error, reason}` / `{:invalid_normalize_return, answer}`),
  never landed half-normalised.
- `lookback_seconds` on a stream (see Fixed).
- `Adapters.SalesforceBulk20.StrictTransport`: the strict Bulk 2.0
  fixture transport, now public, for hosts and connector packages to test
  streams with. It honours the cursor and keyset conditions, `WHERE`
  comparisons (`=`, `!=`, `AND`, `OR`) or registered predicates, `query`
  versus `queryAll`, order, `LIMIT`, field projection, result pages
  (`page_size:`) and jobs in progress (`polls_before_complete:`).
- `Adapters.Sync.run/1` takes `adapter_opts:`, handed to the adapter on
  every batch (Bulk 2.0: `:max_polls`, `:poll_backoff`, `:sleep`).
- Partition maintenance: `Retention.ensure_partitions!(repo, table,
  months_ahead: n)` keeps the current month and the next `n` months
  partitioned (a plain function to schedule, e.g. from an Oban cron
  worker), `Retention.ensure_partition!/3`, and
  `Retention.Migration.partition_by_month/2`, which converts the
  codegen-created SourceRecord table into the monthly-partitioned one
  without a hand-copied column list. The DEFAULT partition now carries
  the identity exclusion every month partition carries
  (`Retention.Migration.default_exclusion/1` adds it to an existing
  table).

### Changed — what dependents must know

- **Phone digests change for these inputs** (email and `:none` digests
  are unchanged, and so is a number already written as `+<country code>`
  with only spaces, `-`, `.`, `(`, `)`, `/` between the digits, such as
  `+1 (555) 010-0199`):
  - a number without a leading `+` (`416-555-0199`, `1-416-555-0199`,
    an integer) used to digest its bare digits; it now digests as
    `+<default_country_code><national number>`, or is **refused** when no
    `:default_country_code` is configured;
  - extension digits (`x12`, `ext. 12`, `#12`, `;ext=12`, `,12`) are no
    longer appended;
  - `(0)` inside an international number (`+44 (0)20 7946 0000`) is
    removed;
  - a `+` that is not the first character, letters before the number, a
    `00`/`011` dialling prefix, a country code 1 number without exactly
    ten national digits, and numbers outside 7–15 digits are refused
    (they used to digest their digits).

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
