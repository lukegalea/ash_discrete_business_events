<!-- SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events> -->
<!-- SPDX-License-Identifier: MIT -->

# The Salesforce adapter

The adapter boundary is real and **compile-time verified**: a
source's `adapter` must export every `Adapters.Adapter` callback —
`cursor_field/1`, `fetch_batch/5`, `api_calls_per_batch/0` — or the host
does not compile; a source declaring more than one `auth` edge is
rejected outright.

**`Adapters.SalesforceBulk20`** is the Salesforce adapter: one query
job per sync — `WHERE (<stream where>) AND (<cursor condition>) ORDER BY
SystemModstamp, Id` — polled to completion with capped exponential
backoff, results downloaded page by page (each extra page an accounted
API call) and parsed as RFC 4180 CSV by `Adapters.SalesforceBulk20.CSV`,
so quoted fields keep their commas, doubled quotes and line breaks. A job
still in progress when the poll limit runs out (`max_polls`, default 120)
is never downloaded as if done: `Sync.run/1` returns
`{:error, %Adapters.JobTimeout{landed:, cursor:, refused:}}` and the feed
pauses. **Budgets are data**: every transport call — the create, each
poll, each download — is accounted against the source's `rate_budget`;
exhaustion raises `Adapters.BudgetExhausted` inside the job — the job FAILs
visibly, lineage records it, `Sync.run/1` returns
`{:error, %Adapters.BudgetExhausted{landed:, cursor:}}`, and the feed PAUSES
at the last completed batch's cursor (never degrades). Tokens come from the configured
`Adapters.AuthProvider` (an auth edge such as Nango yields tokens; a connection id
is never an action argument; the HTTP seam is a behaviour — CI runs the
adapter against fixture transports, never a live org).

**The cursor.** Datetime cursor values are written as unquoted SOQL
literals (`SystemModstamp > 2026-01-04T11:31:15.000Z`, UTC, milliseconds);
SOQL refuses a quoted datetime. A batch that is not cut by `limit:`
resumes from its largest `SystemModstamp` **less the stream's
`lookback_seconds`** (default 300): a row committed after the query's
snapshot with a stamp at or below that maximum is read by the next run,
and the re-read overlap lands as identical no-ops. `lookback_seconds 0`
resumes strictly after the maximum. An empty batch after a full one (the
last batch held exactly `limit` rows) has caught up too: it resumes from
that batch's last stamp less the lookback. A batch the limit
cuts may have cut a tie of equal stamps, so it resumes from a keyset
cursor — the last row's `SystemModstamp` **and** `Id`:

```text
SystemModstamp > T OR (SystemModstamp = T AND Id > 'last id')
```

The rest of the tie, however large, comes in the next batch, and every
row is served exactly once across the resumed batches. Persist the cursor
map as returned; the stream's `select` must include `Id` and
`SystemModstamp`.

**A static filter.** `where` on a stream is a SOQL condition, written in
parentheses and ANDed with the cursor condition. It is trusted source
code, spliced into the query verbatim — never build it from user input.

```elixir
stream :won_opportunity do
  select "SELECT Id, Name, Amount, SystemModstamp FROM Opportunity"
  where "StageName = 'Closed Won'"
end
# first sync: … FROM Opportunity WHERE (StageName = 'Closed Won') ORDER BY SystemModstamp, Id
# later:      … WHERE (StageName = 'Closed Won') AND (SystemModstamp > 2026-03-01T09:18:00.000Z) …
```

`where` applies to every sync, so never make it relative to the clock. A
permanent `where "CreatedDate = LAST_N_DAYS:730"` slides with each run: a
record that ages out of it is never read again, so its later edits never
land, and what the stream holds depends on when each run happened rather
than on the source's history (a re-sync from an earlier cursor, or a
second environment syncing the same org, lands a different set).

**A window for the first sync.** `initial_window` bounds the backfill
instead. It is ANDed in (after `where`) only while the stream has no
cursor position, for every batch of that first sync, across runs, until a
batch catches up; the cursor carries `"initial_window" => true` until then.
The batch that catches up always returns a position, even when the window
matched nothing (then the query's start, less `lookback_seconds`). From
there on, syncs are incremental from the cursor and unwindowed, so a
record the window left out lands as soon as it is edited.

```elixir
stream :opportunity do
  select "SELECT Id, Name, CreatedDate, SystemModstamp FROM Opportunity"
  initial_window "CreatedDate = LAST_N_DAYS:730"
end
# first sync: … FROM Opportunity WHERE (CreatedDate = LAST_N_DAYS:730) ORDER BY SystemModstamp, Id
# later:      … FROM Opportunity WHERE (SystemModstamp > 2026-03-01T09:18:00.000Z) …
```

A `nil` cursor (a deliberate full re-sync) is a first sync again, so it
is windowed too: it does not see records outside the window, and a record
that had already landed and was deleted since keeps its last landed
version. For a repair re-sync that must see every record, pass
`initial_window: false` to `Sync.run/1`. Like `where`, the window is
trusted source code. The adapter must support it
(`supports_initial_window?/0`; `SalesforceBulk20` does), or the host does
not compile.

**A region per record.** A source lands in its one `region` unless it
declares a `region_resolver`, a `{module, function, args}` in the host
called with each raw row, returning `{:ok, region}` for `region` or one
of the source's `regions`, or `{:error, reason}`:

```elixir
source :salesforce do
  adapter AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
  region :us
  regions [:ca]
  region_resolver {MyApp.Residency, :region_of, []}
  # …
end
```

Each admitted row lands in its own region, tagged with that region's
name. A row whose resolver errors, or names a region the source does not
allow, is refused: it lands nowhere, never under a default, and the sync
summary reports it in `refused` (`%{external_id:, reason:}`). `regions`
without a resolver are a compile error. A run-wide `region:` passed to
`Sync.run/1` is refused on a source with a resolver, and must otherwise
be one of the source's allowed regions.

**Deleted and archived rows.** A plain `query` returns neither deleted
rows nor archived activity records. Declare the stream `query_all true`
and the job runs as Bulk 2.0 `queryAll`; the default stays `query`.

```elixir
stream :task do
  select "SELECT Id, Subject, IsDeleted, SystemModstamp FROM Task"
  query_all true
end
```

A row the source reports as deleted lands through `land` like any other
observation: as a **new version of its source record**, whose raw payload
carries the source's own flag (`"IsDeleted" => "true"`) and whose
`source_metadata["deleted"]` is `true` — the one deletion marker to read
downstream, whatever the source calls its flag (an adapter reports it
through the optional `deleted?/2` callback; live versions carry no
`"deleted"` key). It is never a hard delete — the earlier versions stay
readable as-of — and the adapter invents no tombstone. What a deletion
*means* (say, retracting what the record asserted) is for the mapping to
decide. Because the flag is the only signal, a `query_all` stream whose
`select` omits `IsDeleted` is refused at its first sync rather than
landing deleted rows that look live.

**Merged records.** Salesforce merges duplicates: the losing record is
deleted and its `MasterRecordId` names the survivor. Add `MasterRecordId`
to the `select`, and the version a merged-away row lands also carries
`source_metadata["merged_into"] = "<survivor id>"` next to
`"deleted" => true` — the one merge marker to read downstream, whatever
the source calls its field (an adapter reports it through the optional
`merged_into/2` callback). A plain deletion carries only `"deleted"`, a
live or restored version neither, and a deleted row whose `MasterRecordId`
is empty is a plain deletion. The raw payload is untouched.

A merged-away row whose `MasterRecordId` is not selected lands as a plain
deletion. Whether an object can merge is the host's call, so declare it:
`merges true` implies `query_all` (a merged-away row is a deleted row),
the `select` must name `MasterRecordId`, exactly so cased, or the host does
not compile (adapters check their own field through the optional
`stream_problems/1` callback), and a batch whose rows lack the
`MasterRecordId` key is refused before anything lands. A stream without
`merges` is not checked.

```elixir
stream :account do
  select "SELECT Id, Name, IsDeleted, MasterRecordId, SystemModstamp FROM Account"
  merges true
end
```

```elixir
# the sync job template (the host's Oban job calls this):
{:ok, summary} =
  AshDiscreteBusinessEvents.Adapters.Sync.run(
    source: Info.source(MyApp.BusinessEvents, :salesforce),
    stream: Info.stream_of(source, :opportunity),
    source_record: MyApp.Platform.SourceRecord,
    cursor: last_sync_run.cursor,          # cursor-as-data, never job args
    sync_run: sync_run.id,                 # stamped on every landed version
    lineage_job:
      AshDiscreteBusinessEvents.Lineage.job(:sync,
        source: :salesforce, stream: :opportunity
      )
  )

summary.landed   # NEW periods (identical re-observations are no-ops)
summary.cursor   # the water mark to persist on the sync-run record
summary.refused  # rows the region_resolver refused ([] without one)

# the versions THIS run landed, for the next step (map, project, notify):
AshDiscreteBusinessEvents.Adapters.Sync.landed_versions(
  MyApp.Platform.SourceRecord,
  sync_run.id
)
```

With `sync_run:`, every version the run lands carries the reference in
`source_metadata["sync_run"]`. An identical re-observation lands nothing
and keeps the reference of the run that landed it, so the versions
stamped with a reference are exactly the versions that run landed.

**Testing a stream.** `Adapters.SalesforceBulk20.StrictTransport` is a
public fixture transport: a host tests its streams against it alone,
with no SOQL parser and no Elixir twin of a stream's window of its own.
`stage/2` rows per sObject in the test process, pass
`transport: StrictTransport`, and it answers the adapter's SOQL as an
org would:

```elixir
StrictTransport.stage(
  %{"Account" => account_rows, "Contact" => contact_rows},
  today: ~D[2026-03-02],
  strict_fields: true
)
```

The full list of what it evaluates and refuses (rows per object, the
`WHERE` grammar and its literals, field types, `LAST_N_DAYS` and the
`time_zone:` it counts in, `strict_fields`, `query` versus `queryAll`,
paging and job state) lives in one place, the
[`StrictTransport` moduledoc](https://github.com/lukegalea/ash_discrete_business_events/blob/HEAD/lib/ash_discrete_business_events/adapters/salesforce_bulk20/strict_transport.ex).

### The fixture corpus (demo input)

`priv/fixtures/salesforce/` — a synthesized but realistic dev-org-shaped
Opportunity export: **nine monthly Bulk 2.0 snapshots, 68
opportunities, 133 version transitions, 422 rows**, deterministic and
hash-derived (`generate_corpus.exs` reproduces the CSVs
byte-for-byte), **CC0-1.0** — data, free of rights. It deliberately
exercises: growth over time, stage transitions (the raw layer's periods
ARE the transitions), amount amendments (corrections), and one **late
arrival** (subject `…0003`'s March row carries a SystemModstamp older
than February's maximum).

Import it through the FULL land → map → ledger pipeline:

```elixir
{:ok, summary} =
  AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.FixtureCorpus.import(
    host: MyApp.BusinessEvents,
    source: :salesforce,
    stream: :opportunity,
    source_record: MyApp.Platform.SourceRecord,
    ledger: MyApp.Platform.Ledger,
    mapping_name: :opportunity_stage_changed,
    mapping_version_resource: MyApp.Platform.MappingVersion
  )

summary # %{runs: 9, landed: 201, ledger_events: 201, corrections: 0, cursor: …, version_hash: …}
```

The import publishes → validates → **activates** the mapping version
first (provenance joins real `MappingVersion` rows), runs the sync
template per snapshot (real SourceRecord periods; identical re-sights
are temporal no-ops), and folds every landed record through the active
mapping — recording to the ledger ONLY at genuine truth transitions
(the [corrections rule](mappings.md), folded against ledgered truth-points).
**Idempotent**: re-importing lands nothing and records nothing. The
test suite runs the corpus end-to-end — landed periods → ledger events
→ a projector → as-of reads mid-history.
