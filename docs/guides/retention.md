<!-- SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events> -->
<!-- SPDX-License-Identifier: MIT -->

# Retention and erasure

Raw SaaS payloads are the erasable class; ledger canonical payloads are
**PII-minimal by design** (the mapping rules keep structural facts
only). The raw layer therefore has its own retention machinery. It does
not settle retention for the rest of a host.

**What retention deletes.** The raw table keeps every version of every
record: a version's period is `valid_at = [fetched_at, next
observation)`, and the current version's period is open-ended.
`Retention.purge_ended_before/3` deletes, in one region, the versions
whose period ended before a cutoff (`upper(valid_at) < cutoff`). The
cutoff must be in the past: a future one raises `ArgumentError`, so a
sign slip (a year ahead instead of a year back) deletes nothing.

```elixir
AshDiscreteBusinessEvents.Retention.purge_ended_before(
  MyApp.Platform.SourceRecord,
  DateTime.add(DateTime.utc_now(), -365, :day),
  ledger: MyApp.Platform.Ledger,
  region: :us,
  batch_size: 1_000                     # the default
)
# {:ok, %{deleted: 4_213, batches: 5}}
```

**An operator job.** The purge is scoped to one region and spans every
tenant of the table, as `erase_subject/5` does. With context
(schema-per-tenant) multitenancy each tenant has its own table; the
purge deletes from the table the resource names, not from each
tenant's.

**What it never deletes.** A version whose period is open-ended: the
current version of every record, however long ago the record was first
seen and however long it has gone unchanged. A record whose last version
was closed without a successor (a temporal destroy) loses that version
only once its end is before the cutoff. A record deleted at the source
keeps its deletion-marker version, which is its current one. Versions of
other regions are not touched, and neither is the ledger.

**What it loses.** Purged versions are gone, and the raw history before
the cutoff shows only what survived. The `:at` read at an instant before
the cutoff leaves out every record whose version at that instant was
purged, and `:history` starts at a record's oldest surviving version.
`Retention.purged_before(source_record, ledger, region)` returns the
latest cutoff a purge started to, and `Mappings.Backfill.run/1` refuses
a range whose `from` is `nil` or before it
(`{:error, {:range_purged, %{from:, purged_before:}}}`): a backfill
cannot cover purged time.

**How it deletes.** In batches of up to `batch_size` rows, each one
`DELETE` statement, until a batch deletes nothing. The loop is bounded:
the cutoff is in the past and only versions that have already ended
match. Like erasure, it is SQL through the resource's repo, not an Ash
action, so no policy runs: call it from trusted code. When there is
anything to delete it first records a ledger tombstone,
`:"retention.versions_purged"`, with the table, the region and the
cutoff (**structural facts only** — never payloads, the leak rule); a
refused tombstone deletes nothing. The tombstone is written before the
first batch, so it means "a purge to this cutoff started", not that it
finished; running the purge again deletes what a stopped run left.

**The index.** The `:source_record` macro declares the index the
predicate needs (`<table>_ended_versions_index`, on
`region, upper(valid_at)` where the period has ended), so
`mix ash.codegen` adds it to your migrations. It is built
`CONCURRENTLY`, in a migration of its own that runs outside a
transaction, so it does not block landing. A table other than
`source_records` is named to the macro too:
`use AshDiscreteBusinessEvents.Resources, {:source_record, table: "raw_records"}`
(the resource does not compile when the two differ).

**Hosts schedule it.** The package owns no processes. An Oban cron
worker in your app:

```elixir
defmodule MyApp.Workers.PurgeEndedSourceVersions do
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  @impl Oban.Worker
  def perform(_job) do
    cutoff = DateTime.add(DateTime.utc_now(), -365, :day)

    for region <- [:us, :ca] do
      {:ok, _counts} =
        AshDiscreteBusinessEvents.Retention.purge_ended_before(
          MyApp.Platform.SourceRecord,
          cutoff,
          ledger: MyApp.Platform.Ledger,
          region: region
        )
    end

    :ok
  end
end

# config/config.exs
config :my_app, Oban,
  plugins: [
    {Oban.Plugins.Cron,
     crontab: [{"0 3 * * *", MyApp.Workers.PurgeEndedSourceVersions}]}
  ]
```

Run it outside a transaction (an Oban job is), or every batch commits
with the caller's transaction.

**Why the raw table is not partitioned.** An earlier design (never
released) partitioned it by `fetched_at`, month by month, and purged by
dropping whole months. It was removed because:

- **The key stops protecting the history.** On a table partitioned by
  `fetched_at`, the primary key becomes `(id, fetched_at, valid_at
  WITHOUT OVERLAPS)`. Every version has its own `fetched_at`, so the key
  no longer stops two versions of one record from overlapping, and the
  resource snapshot no longer matches the table.
- **The identity exclusion only works per partition.**
- **Purging can delete current data.** Dropping a month deletes the
  *current* version of every record first seen in that month that has
  not changed since.
- **Codegen can't own the table.** Postgres 18 can't put the partition
  column into a temporal key or an exclusion with equality, and it can't
  partition an existing table in place.

Partitioning may come back only if measured volume demands it. It would
need a partition key that the temporal primary key and the identity
exclusion both contain with equality (`fetched_at` is in neither), a
migration that rebuilds the table (Postgres cannot partition one in
place), and a way for `mix ash.codegen` to own the partitioned table
(the generator emits the primary key and the exclusion on the parent and
does not model partitions).

**Erasure-as-event**: `Retention.erase_subject/5` records the tombstone
FIRST — `:"retention.subject_erased"` with the subject descriptor — then
deletes the subject's raw rows through the table machinery. The tombstone
is the ledger's native answer to GDPR: it records THAT a subject's raw
data was purged, while the ledger's canonical facts stay (PII-minimal by
design).

**Tombstones in a host's ledger**: both actions take `record_opts:`
(the `tenant:`, `actor:` and `authorize?:` the ledger's `record` runs
with) and `context:` (where a host's ownership rides), so a multitenant
or owned ledger can hold them. `Retention.tombstone/5` is the
tombstone's record input as data, for a host whose erasure is not this
module's (a crypto-shred) and that records the same fact in the same
vocabulary.

**The honesty note (re-sync after erasure)**: erasure is LOCAL
retention, not source revision. The SOURCE still holds its data; the
next sync re-lands the subject's current state as NEW history (fresh
periods at the fetch instant). The erased instants stay erased — a
re-sync never resurrects purged history, it re-observes the present.

**PII minimization at mapping time**: the closed vocabulary now carries
a lint-level guard — canonical targets named like obvious direct
personal data (`email`, `phone`, `ssn`, …) are REFUSED at compile time;
PII belongs in the raw layer, and `unmapped_because` is the documented
way to name the gap. The one exception is a keyed digest: a personal-data
name plus `_digest` (`email_digest`) is accepted when its value comes
from the `digest` operator, and refused from any other operator — a plain
copy under a digest's name would be plaintext that looks like a
pseudonym. Not a PII oracle — it catches the obvious,
cheaply, at compile time.
