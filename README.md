# AshDiscreteBusinessEvents

<!-- SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events> -->
<!-- SPDX-License-Identifier: MIT -->

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![EPUB render](https://img.shields.io/badge/SPDX-MIT-blue.svg)](REUSE.toml)

The canonical discrete business-event ledger for Ash: external SaaS history
(Salesforce, Stripe, product databases) enters the platform through one typed
boundary — **land → map → ledger** — instead of ad-hoc projectors.

## Executive summary

A first-party public package providing four things as Spark DSL + resource
macros:

1. **SourceRecord** — the raw-landing layer: the raw payload as observed,
   upgraded to *temporal version history* (append-only with change history,
   never upsert-in-place), **stream in the identity** — fixing the E1 known
   gap structurally — zone/region admission checked on the land path
   (refuse-until-tagged), cursor-as-data, and sync-reset as an explicit
   operator action.
2. **The Ledger** — a dedicated `AshEvents.EventLog` (the dedicated-log
   pattern, not the central audit log) whose rows *are* canonical discrete
   business events: who/what/when/why plus `occurred_at` vs `observed_at`,
   a **commit-order `sequence` per region** (per-region advisory-xact-lock
   taken before insert — the audit log's lesson inherited verbatim), a
   **per-region hash chain**, corrections-as-events via `supersedes_event_id`,
   and delivery-level idempotency via `delivery_key`.
3. **Mappings as data** — a versioned, content-hashed mapping DSL (source
   payload → canonical event), optional DMN classification via `ash_decisions`,
   and provenance per rule-application recorded on every ledger row. No
   hard-coded projectors.
4. **The adapter boundary** — Salesforce Bulk API 2.0 first; Nango strictly
   at the auth edge (ADR 0011); Meltano-class tools as workbench, never
   center (ADR 0010).

The ledger is **not** temporal (create-only facts — corrections are new rows,
never rewrites); the raw layer and derived projections **are** (the ADR 0049
mandate, applied precisely). Lineage is emitted at job granularity with an
exported run-id contract; the leak rule is a mechanized acceptance test.
Simulated events get a **separate generated twin resource** — simulated and
real events cannot merge, structurally.

The package ships **resource macros, not concrete modules**: Spark builds
policies at the package's compile time, so concrete modules can't take host
policy blocks — macros inherit the host's grant union natively. Landing
external data is exactly the kind of action a tenant must be able to govern.

## Usage

```elixir
defmodule MyApp.BusinessEvents do
  use AshDiscreteBusinessEvents, domains: [MyApp.BusinessEvents]

  business_events do
    source :salesforce do
      adapter MyApp.Adapters.SalesforceBulk20
      auth :nango, provider: "salesforce"
      cursor :system_modstamp
      region :us
      rate_budget [daily: 250_000]

      stream :opportunity do
        select "SELECT Id, Name, StageName, Amount, SystemModstamp, LastModifiedById FROM Opportunity"
      end
    end

    mapping :opportunity_stage_changed, source: {:salesforce, :opportunity} do
      map :stage, from: "StageName", type: :string
      map :amount, from: "Amount", type: :integer
      map :occurred_at, from: "SystemModstamp", type: :utc_datetime_usec

      constant :source_system, value: "salesforce"

      unmapped_because :owner_email, "PII — kept out of canonical events"
    end
  end
end
```

Resources are instantiated on the host's own base:

```elixir
defmodule MyApp.Platform.SourceRecord do
  use Ash.Resource, domain: MyApp.BusinessEvents, data_layer: AshPostgres.DataLayer
  use AshDiscreteBusinessEvents.Resources, :source_record
end
```

## Status — the slice plan

| Slice | Delivers |
|---|---|
| **BIZEV-2** | Contracts frozen — DSL sections, ledger row shape and SourceRecord identity pinned by fixture tests; review checklist (`docs/REVIEW.md`) |
| **BIZEV-3** | SourceRecord: the temporal raw-landing layer |
| **BIZEV-4** | The Ledger: the dedicated AshEvents log — locked, chained, append-only |
| **BIZEV-5** | The mapping engine: rules as versioned, content-hashed data |
| **BIZEV-6** | Lineage integration: the run-id contract, batch-granular emission, the leak rule |
| **BIZEV-7** | Salesforce Bulk API 2.0 vertical + the fixture corpus (the honest demo input) |
| **BIZEV-8** | Temporal canonical projections over the ledger, with a package-owned region-scoped drain |
| **BIZEV-9** | Corrections & late-arrival semantics |
| **BIZEV-10** | Simulation twin (closes SIM-NAMESPACE-ISOLATION) |
| **BIZEV-12** | Retention & GDPR: batched purge of ended versions, erasure-as-event, PII lint |
| **BIZEV-13** | The BPMN trigger bridge: nudge-on-append + sweep, `process_ref` |

All of the slices above are on `main`. Demos follow [the honest demo
path](#the-honest-demo-path-8): external history shown in a demo comes from
the fixture corpus through the ledger, never from anywhere else.

## The ledger (BIZEV-4)

A dedicated `AshEvents.EventLog` whose rows *are* canonical discrete
business events (design §1.4, §5.1) — plus its **simulation twin** from the
same declaration (§5.6, SIM-NAMESPACE-ISOLATION: two modules, two tables;
sim rows carry `simulated: true` and a `simulation_run` label, and can
never reach a real projector's rebuild because the real rebuild reads the
real module's table):

```elixir
defmodule MyApp.Platform.Ledger do
  use Ash.Resource,
    domain: MyApp.BusinessEvents,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshEvents.EventLog, AshDiscreteBusinessEvents.Ledger.Extension]

  use AshDiscreteBusinessEvents.Resources, {:ledger,
    repo: MyApp.Repo,
    table: "ledger_events",
    simulation_table: "ledger_simulation_events",
    domain: MyApp.BusinessEvents}

  policies do
    # your grants govern record / the region-scoped reads / the alarmed
    # cross_region_read natively
  end
end
```

The row is the §1.4 table, concrete: `action` rides the event kind
(projector-dispatchable as-is) with `data` the canonical payload; the
subject and actor ride as **descriptors, never foreign keys**;
`occurred_at` (source truth) / `observed_at` (when we learned) /
`sequence` (commit order) are three clocks answering three questions;
`context` + `provenance` (mapping name, version hash, source record);
`supersedes_event_id` — corrections are new rows, never rewrites;
`delivery_key` — webhook idempotency below source idempotency; `region` +
`residency_tag`.

The machinery, owned here:

- **Commit order**: the `record` path takes a per-region advisory
  xact lock **before** insert (`RegionLockKeyGenerator`), so the
  bigserial `sequence` is assigned only after the previous same-region
  writer committed — *within one region, sequence order is commit order*.
  A plain bigserial without the lock is the canonical wrong thing to
  build a feed on; the three caveats are documented on the generator and
  pinned by a permanent concurrent-writers test.
- **Tamper evidence**: per-region SHA-256 hash chains, written by a
  `BEFORE INSERT` trigger and verified in SQL with the same expression:

  ```sh
  mix bizev.verify_chains --resource MyApp.Ledger [--region us] [--json]
  ```

- **Append-only**: update/destroy actions do not exist, AshEvents' stock
  create is removed, and the emitted immutability trigger refuses UPDATE
  and DELETE at the database. Correct a wrong entry by recording a new
  one.
- **Region discipline (§6)**: consumer reads (`by_region`, `feed`,
  `by_subject`, `by_id`) all require a region; `feed` is the
  high-watermark commit-order feed. The one gated exception,
  `cross_region_read`, needs two or more explicit regions and records a
  `:"region.disclosure"` row **in each queried region's chain** — a
  cross-region total is shown with its jurisdictions, never without.

```elixir
MyApp.Platform.Ledger.record!(%{
  event_kind: :"opportunity.stage_changed",
  region: :us,
  residency_tag: "us",
  subject_type: "crm.opportunity",
  subject_external_id: "0065f000003Xy7ZAAS",
  occurred_at: occurred_at,
  provenance: %{mapping_name: "...", mapping_version_hash: "...", source_record_id: "..."},
  data: payload
})

# The commit-order feed for a consumer's cursor:
MyApp.Platform.Ledger.feed!(:us, %{after_sequence: last_seen_sequence})
```

## The raw layer (BIZEV-3)

Instantiate the SourceRecord on your own base — the resource macro, not a
concrete module, so your policies govern the land and read actions natively:

```elixir
defmodule MyApp.Ingestion.SourceRecord do
  use Ash.Resource,
    domain: MyApp.BusinessEvents,
    data_layer: AshPostgres.DataLayer

  use AshDiscreteBusinessEvents.Resources, :source_record

  postgres do
    table "source_records"
    repo MyApp.Repo
  end
end
```

The macro emits the temporal raw layer (design §1.3):

- **One record per `(source, stream, external_id, region)` identity**, with
  version history as periods: `valid_at = [fetched_at, next observation)`.
  The identity is period-aware `WITHOUT OVERLAPS` (a GiST exclusion
  constraint) — **stream and region live in the identity**, structurally
  fixing the two-streams-one-id collision. There are NO hand-rolled
  `valid_from`/`valid_until` columns; the temporal extension owns validity.
- **`land` is idempotent at the source layer**: identical content (same
  payload and cursor) is a temporal no-op; changed content splits the
  period at the observation instant — history is never overwritten. The
  decision is made against the version valid *at `fetched_at`*, so a
  late-arriving duplicate of already-observed content is a no-op, not a
  new period.
- **Zone/residency admission at land**: the land action refuses until the
  observation is tagged, and refuses a tag that does not admit into the
  target region (ADR 0042: admission is checked where data is first
  written, never at egress).
- **Cursor-as-data**: `cursor` and `fetched_at` ride the observation;
  `advance_cursor` and `reset_cursor` are explicit actions whose changes
  are splits — cursor history is observation history, never a rewrite.
  Re-sync after reset can neither duplicate (identical content is a no-op)
  nor silently revise (changed content opens a visible new period).
- **As-of reads**: `SourceRecord.at(source, stream, external_id, region,
  as_of)` answers *what did the source say at T* as an index-backed
  containment read, not a replay.
- **History reads**: `SourceRecord.history(source, stream, external_id)`
  returns every landed version of a record, sorted by `region`, then
  period (oldest first), then `id`: each region's versions form one
  timeline, the current one last, and two regions' versions never
  interleave. `%{region: region}` as the fourth argument narrows to one
  region's record. It is an Ash read (`:history`), so the host's policies
  and tenancy narrow it as they narrow every other read: read history
  through it, not by querying the table. Only the root query reads every
  period; policy subqueries and relationships loaded on the results
  answer at now, so a membership revoked in the past grants nothing. It
  takes keyset pagination (`page: [limit: n]`), and refuses an explicit
  `as_of` (`SourceRecord.HistoryAsOf`) rather than dropping it.

```elixir
{:ok, landed} =
  MyApp.Ingestion.SourceRecord.land(%{
    source: :salesforce,
    stream: :opportunity,
    external_id: "0065f000003Xy7ZAAS",
    region: :us,
    residency_tag: "us",
    raw_payload: payload,
    cursor: %{"system_modstamp" => "2026-10-01T14:09:30.000+0000"},
    fetched_at: fetched_at
  })

# What did the source say on Oct 1?
MyApp.Ingestion.SourceRecord.at(:salesforce, :opportunity, "0065f000003Xy7ZAAS",
  :us, ~U[2026-10-01 16:00:00.000000Z]
)

# Every version it went through, in landing order
MyApp.Ingestion.SourceRecord.history!(:salesforce, :opportunity, "0065f000003Xy7ZAAS",
  %{region: :us}
)
```

## The mapping engine (BIZEV-5)

A `mapping` declares one event kind's rule for turning a SourceRecord
observation into canonical event fields. The body's vocabulary is
**closed and schema-verified** — a typo is a compile error, and each
operator accepts only its own options:

- `map :target, from: "Path", type: :atom` — payload path → target key,
  cast to the Ash type; an absent path writes nothing (no silent nils).
- `decode :target, from: "Path", cases: %{"source" => "canonical"}`
  (optional `default:`) — a translation table. A present value with no
  case is a **loud apply-time error**; routing surprises must not fold
  silently.
- `coalesce :target, from: ["A", "B"]` — the first non-nil value, in
  priority order.
- `concat :target, from: ["A", "B"], separator: " / "` — the non-nil
  parts joined.
- `constant :target, value: "fixed"` — a fixed JSON-term value.
- `digest :target_digest, from: "Path", normalize: :email` — the keyed
  digest of a payload value: lowercase hex HMAC-SHA256 of the
  normalised value, under a secret the host supplies. For a contact
  point that must be comparable across events but never readable. See
  [Keyed digests](#keyed-digests) below.
- `unmapped_because :target, "why"` — refusal by name: a deliberately
  unmapped key and its reason are authored data carried on the artifact
  and surfaced on every apply, never a silent absence.

The compiler refuses redundancy **by name** (two operators writing the
same target key fail compilation, each named with its operator and
declaration position) and the known footguns (empty path/case lists, a
nil `constant`). It also enforces the **occurred-vs-observed discipline**
(§1.3): every mapping must extract `occurred_at` — the source's truth
time — from the payload with a datetime type. The mapping owns no clock;
observed time is the write's business.

### Keyed digests

`digest` writes `HMAC-SHA256(secret, normalised value)` as lowercase hex,
so two events about the same address carry the same digest and nothing a
reader could reverse without the secret. An unkeyed hash of an email or
phone number can be reversed by guessing candidates; a keyed one cannot.

```elixir
digest :email_digest, from: "ContactEmail", normalize: :email
digest :phone_digest, from: "ContactPhone", normalize: :phone
```

- `normalize` is required: `:email` (trim, then lowercase), `:phone`
  (E.164, below) or `:none` (unchanged).
- `:phone` writes the number as E.164, `+<digits>`, so one number digests
  alike however it was spelled. A value with **no digits at all** (`N/A`,
  `TBD`, `none`, `-`) gives no digest, like a blank one: it carries no
  number, and the row still maps. A leading label ending in a colon
  (`Tel: `, `Phone: `) is dropped. Extensions are dropped (the number ends
  at the first letter, `#`, `;` or `,`: `x12`, `ext. 12`, `;ext=12`), and
  `(0)` inside an international number is removed. A number written with
  a leading `+` carries its country code. A number without one needs
  `config :ash_discrete_business_events, :default_country_code, "1"`
  (read at call time; default none): its trunk prefix is dropped (a
  leading `1` before ten digits for country code 1, a leading `0`
  otherwise, none for Italy, `39`) and `+<code>` is prefixed. Without a
  default, a national number is **refused** — never guessed. A value
  whose digits cannot be read as one number is refused too: no digits
  before the first letter (`x12`, `Tel 416…` without the colon), a
  dialling prefix (`00`, `011`), characters other than ASCII digits,
  spaces, `-`, `.`, `(`, `)`, `/` and one leading `+`, a country code 1
  number without exactly ten national digits, and numbers outside 7–15
  digits. A refusal fails the run and never echoes the value.
- A nil or blank value gives no digest: the target is not written, like
  every other operator.
- The secret is a `{module, function, args}` the host owns, set once in
  `config :ash_discrete_business_events, :digest_secret, {module,
  function, args}`. The function returns a binary of **at least 32
  bytes** and is **called each time a digest is computed** — never
  compiled in, never cached, never stored on the mapping artifact. A
  missing or short secret, or a function that raises or returns a
  non-binary, fails the run with a clear error; there is no unkeyed
  fallback. The operator has no `secret:` option, and a stored artifact
  that carries one fails validation: a mapping version is data, and data
  must not choose a function for the system to run.
- The target name must end in `_digest`. A personal-data name plus
  `_digest` (`email_digest`) is accepted from the `digest` operator and
  refused from any other (see the guard under *Retention & GDPR*).
- Rotating the secret changes every digest. Treat rotation as a planned
  re-digest, not a configuration change.

The contract is the same in `ash_mdm`, so a digest computed by either
package compares equal. With the secret `String.duplicate("k", 32)`:

| `normalize` | Input | Normalised | Digest |
|---|---|---|---|
| `:email` | `"  Jane.Doe@Example.COM "` | `jane.doe@example.com` | `a7a5e5854a251683ffa032c41afbb970213105c294c3349b502d56ea32d89a42` |
| `:phone` | `" +1 (555) 010-0199 "` | `+15550100199` | `d9f95a9f02f3b6347da530976fc2ee5496d032b4aaaf2ec200cfcc2e5b64beea` |
| `:none` | `"Synthetic Value 42"` | `Synthetic Value 42` | `f2784317156bec33396ff2924df4d8803eee912671d4b50c402cecc22446fa9b` |

The E.164 phone vectors (`:default_country_code` as shown):

| Input | Default | Normalised | Digest |
|---|---|---|---|
| `"+1 416 555 0199"`, `"+1 416 555 0199 ext. 12"`, `"+1-416-555-0199;ext=12"`, `"Phone: +1 416 555 0199"` | — | `+14165550199` | `a65dced4a97c1b0a4cd2298d8d92952a6083e48746549b665f7c3a03702544c0` |
| `"416-555-0199"`, `"1-416-555-0199"`, `"416.555.0199 x12"`, `"Tel: 416-555-0199"` | `"1"` | `+14165550199` | `a65dced4a97c1b0a4cd2298d8d92952a6083e48746549b665f7c3a03702544c0` |
| `"+44 (0)20 7946 0000"` | — | `+442079460000` | `290cd181a149eb35649a39089f65cdcb82438248a6c643ca0d1acd18158e6521` |
| `"020 7946 0000"` | `"44"` | `+442079460000` | `290cd181a149eb35649a39089f65cdcb82438248a6c643ca0d1acd18158e6521` |
| `"N/A"`, `"TBD"`, `"none"`, `"-"` | any | — | none (`nil`) |
| `"416-555-0199"` | none | refused | — |

### Rules as data

Each declaration compiles to a canonical artifact and a content hash (8
hex chars of the artifact's SHA-256). **The hash covers the operators in
declaration order** (§13.3): the ops are serialized as a *list* — never
Map iteration — so reordering the rules is a different rule, with a
different hash. The name is part of the hash on purpose: the mapping
name *is* the event kind the rule emits, so a rename mints a new
version rather than masquerading as the same rule.

The artifact is published into a `MappingVersion` resource — the same
snapshot lifecycle as ash_decisions: **draft → validate → activate**.
`validate` re-runs the compiler's structural checks over the *stored*
artifact (a drifted or hand-edited row is refused loudly);
`activate` freezes the version as the name's active one, superseding —
demoting, never rewriting — the previous active. Content never changes
after draft: a changed declaration mints a new version row.

```elixir
defmodule MyApp.Platform.MappingVersion do
  use Ash.Resource, domain: MyApp.BusinessEvents, data_layer: AshPostgres.DataLayer

  use AshDiscreteBusinessEvents.Resources, :mapping_version

  postgres do
    table "mapping_versions"
    repo MyApp.Repo
  end
end

# Publish the declared rule, walk the lifecycle:
{:ok, version} =
  AshDiscreteBusinessEvents.Mappings.publish(
    MyApp.BusinessEvents,
    :opportunity_stage_changed,
    MyApp.Platform.MappingVersion
  )

version
|> MyApp.Platform.MappingVersion.validate_version!()
|> AshDiscreteBusinessEvents.Mappings.activate!()

# The name's active version — what new applies use:
AshDiscreteBusinessEvents.Mappings.active_version(
  MyApp.Platform.MappingVersion,
  :opportunity_stage_changed
)
```

### The apply path

`AshDiscreteBusinessEvents.Mappings.run/3` applies an artifact (or a
stored version) to a raw payload. It is a **pure function** — no clocks,
no actors, no I/O — so rule-version-pinned replay is a property of the
engine, not a discipline of its callers: the same artifact over the same
payload yields the same canonical fields, always.

```elixir
{:ok, canonical} =
  AshDiscreteBusinessEvents.Mappings.run(active_version, source_record.raw_payload,
    source_record_id: source_record.id
  )

canonical.event_kind   # the mapping name — unless a classifier overrode it
canonical.occurred_at  # the source's truth time, from the payload
canonical.data         # the written targets (occurred_at excluded — it has its own ledger column)
canonical.unmapped     # the unmapped_because refusals, by name
canonical.provenance   # %{mapping_name, mapping_version_hash, source_record_id}
```

`canonical.provenance` is the ledger row's join, ready-made: the
`mapping_name` + `mapping_version_hash` pair resolves to exactly one
`MappingVersion` row, so any ledger row points back into replayable data
rather than a code revision. Re-applying vN reproduces vN's outputs
byte-for-byte; activating vN+1 changes the outputs only where its
operators differ.

### Classification is a seam, not a dependency

*Which records become which event kind* — routing, thresholds — is not
the operators' job (they shape the event) and not this package's job. A
mapping may name a module implementing the
`AshDiscreteBusinessEvents.Mappings.Classifier` behaviour
(`classify_with`); it returns `:emit`, `{:emit, kind}`, `{:skip,
reason}`, or `{:error, term}`. An ash_decisions DMN table behind this
behaviour is the host's wiring — the package ships the seam and the
behaviour, never the dependency.

## Lineage (BIZEV-6)

Lineage maps the graph of *what moved* — never who moved it or for whom.
The package exports the contract (`AshDiscreteBusinessEvents.Lineage`) so
host-emitted STARTs and package-emitted COMPLETEs share the vocabulary by
construction, and `AshDiscreteBusinessEvents.RunContext` so fan-outs
inherit parent threading instead of re-deriving it.

**Emission is batch-granular and template-owned** (design §3.1): the unit
of data movement is the sync run (or webhook batch), not the row — N landed
rows are ONE job. `Lineage.run/3` is the job template, ready-made: START
before the batch, COMPLETE after, FAIL loudly on a raise/throw/exit
(re-raised). The AshOpenLineage notifier is registered on NO BIZEV
resource — high-volume machine rows would turn per-row COMPLETEs into
noise (test-pinned, including "landing N rows emits zero events").

**The structural naming vocabulary** (§3.2) — fixed here, shared everywhere:

| Thing | Name |
|---|---|
| sync job | `bizev.sync.<source>.<stream>` |
| webhook job | `bizev.webhook.<source>` |
| replay job | `bizev.replay.<projection>` |
| raw dataset | `bizev.raw.<source>.<stream>` |
| ledger dataset | `bizev.ledger.<region>` — per-region; a cross-region total is never one dataset |
| mapping-rule version | `bizev.rules.<mapping>.v<hash8>` — a mapping version is an INPUT dataset |

Stream ranges appear only as facet-level **counts** (`:counts` on
`emit_complete/3`), never boundary values. The leak rule is an acceptance
test with a bites-proof: actor, tenant, customer and filter-value strings
are injected into every channel the API accepts and asserted absent from
the emitted events — after the checker is proven to fail on a
deliberately-leaking map first.

**Run identity is split by what the run must join to** (§3.3):

- *Operational* runs (sync, webhook, corrections, resets) are
  **correlation-derived** — `Lineage.run_id(:operational)` is the host
  `CorrelationProvider`'s id: one lookup joins the audit log.
- *Derivation* runs (replays, re-mapping backfills) are
  **content-derived** — `Lineage.run_id(%{purpose:, ledger_range:,
  mapping_versions:})` hashes the inputs into a deterministic UUID, so an
  identical replay maps to the SAME run instead of minting a look-alike.
  Lineage carries the derivation edge; the audit log carries the
  operation.

```elixir
job = AshDiscreteBusinessEvents.Lineage.job(:sync,
  source: :salesforce, stream: :opportunity)

run_id = AshDiscreteBusinessEvents.Lineage.run_id(:operational)

AshDiscreteBusinessEvents.Lineage.run(job, run_id, fn ->
  # the batch: land N rows, advance the cursor — one job, one run
  :ok
end)

# …or with facet-level counts on the outputs:
AshDiscreteBusinessEvents.Lineage.emit_complete(job, run_id,
  counts: %{"bizev.raw.salesforce.opportunity" => 42}
)
```

**Fan-out parent propagation** (§3.4) — the process dictionary does not
cross process boundaries, so the parent identity travels as data:

```elixir
# the job template puts the parent into Oban args as a STRING key
# (atom keys miss silently after the JSON round-trip):
args = AshDiscreteBusinessEvents.RunContext.put_parent(args, parent_run_id)

# worker entry re-establishes the scope (host correlation wiring is a
# {module, function} of arity 2 — Correlation.with_correlation/2's shape —
# under config :ash_discrete_business_events, :scope_establisher):
AshDiscreteBusinessEvents.RunContext.enter_from_args(args, fn ->
  # the batch — Lineage.parent_opts/0 now resolves the parent facet
end)

# Task fan-outs pass the parent explicitly — spawn does not inherit scope:
AshDiscreteBusinessEvents.RunContext.fan_out(items, fn item -> ... end)
```

A nested run (depth > 0 per the correlation provider) whose parent id
resolves emits the `parent` run facet; omitted, never fabricated,
otherwise.

## The Salesforce vertical (BIZEV-7)

The adapter boundary is real and **compile-time verified** (§13.2): a
source's `adapter` must export every `Adapters.Adapter` callback —
`cursor_field/1`, `fetch_batch/5`, `api_calls_per_batch/0` — or the host
does not compile; a source declaring more than one `auth` edge is
rejected outright (ADR 0011).

**`Adapters.SalesforceBulk20`** implements the vertical (§7): one query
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
`Adapters.AuthProvider` (ADR 0011: Nango yields tokens; a connection id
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

### The fixture corpus (§8's honest demo input)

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
(§7's corrections rule, folded against ledgered truth-points).
**Idempotent**: re-importing lands nothing and records nothing. The
test suite runs the corpus end-to-end — landed periods → ledger events
→ a BIZEV-8 projector → as-of reads mid-history.

## Corrections & late arrivals (BIZEV-9)

§7's ruling, mechanized: **corrections are events; the original is never
rewritten**. `Ledger.Corrections` holds the truth-point register — every
subject's ledgered `(occurred_at, data, event_id)` — and classifies each
mapped fact against it:

- an **unseen truth point** → a plain new event;
- the **same point, same data** → a replay folding away (identical
  content is never re-recorded);
- the **same point, different data** → a **superseding event** whose
  `supersedes_event_id` points at the current truth at that instant —
  a chained, append-only correction (a second correction supersedes the
  first: each correction is the new present).

The corpus import folds every mapped record through the register, so
**re-imports record nothing** and **retroactive revisions record exactly
the correction**. The fixture variant `priv/fixtures/salesforce/corrections/
revision-2026-06.csv` is the demo: subject `…0004`'s June close restated
(Closed Won → Negotiation) at the SAME SystemModstamp — the source
rewriting history. Armed via `FixtureCorpus.arm_revision!/2` (a restated
truth propagates to every later snapshot, as a rewritten source's would):

- the ledger shows **original + superseding event** (the original's row,
  data and chain hash untouched);
- the projector receives supersession **as data** — ops restate the
  truth and count the correction (the temporal projection reopens the
  period at the correction's own truth instant — BIZEV-8's machinery);
- **as-of reads answer honestly on both sides**: before the truth
  instant the pre-correction value stands unchanged; after it, the
  corrected value.

**Resync after cursor loss** (§7): the operator resets the cursor-as-
data, the full re-sync re-observes everything — identical snapshots
land nothing and record nothing (proven), drifted snapshots land
exactly one new period and exactly one superseding event per restated
truth point. Re-sync can never duplicate (delivery + source idempotency)
and never silently revises (corrections are visible events).

## Re-mapping backfill

A new `MappingVersion` governs rows landed after it is active; history
already landed was mapped by the old one. `Mappings.Backfill` applies a
version over the SourceRecords already landed in a `fetched_at` range, as a
derivation run:

```elixir
{:ok, report} =
  AshDiscreteBusinessEvents.Mappings.Backfill.run(
    host: MyApp.BusinessEvents,
    source_record: MyApp.Platform.SourceRecord,
    ledger: MyApp.Platform.Ledger,
    mapping_version: version,
    range: %{from: ~U[2026-01-01 00:00:00Z], to: ~U[2026-07-01 00:00:00Z]},
    event_attrs: %{subject_type: "crm.opportunity", actor_type: "crm.system"}
  )
```

- **Dry-run is the default** (`dry_run?: false` applies). It writes nothing,
  emits nothing and returns the diff: `counts`, the `changes` (each with
  its `before` and `after` data) and any rows that did not map. It accepts
  a draft version, so it is also the what-if on a mapping before activation.
- Each landed observation is mapped and folded through the truth-point
  register, exactly as the corrections rule does: a new truth point is a
  new event, an identical fact folds away, a changed fact is a **superseding
  event**; the original is never rewritten.
- The run id is content-derived (`Lineage.run_id/1`: purpose, range, mapping
  version), so the same backfill is the same run and a second run writes
  nothing. A real run emits `bizev.remap.<mapping>` with the mapping version
  as an input dataset and the region's ledger as the output; every event it
  records carries `"remap_run_id"` in its provenance.
- A real run plans completely before it writes: a row that fails to map
  stops it with nothing written.
- The caller's actor must be able to read the SourceRecord (the executor
  reads its temporal history) and, for a real run, record on the ledger;
  the ledger's policies then govern each write.

The replay-equivalence gate holds over a backfilled ledger: the projection
rebuilt from scratch yields byte-identical periods to the live drain.

## Retention & GDPR (BIZEV-12, §9 risk 5)

Raw SaaS payloads are the erasable class; ledger canonical payloads are
**PII-minimal by design** (BIZEV-5's mapping rules — structural facts
only). This slice gives the raw layer its retention machinery.
Explicitly does NOT resolve ADR 0024 platform-wide.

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

## The BPMN trigger bridge (BIZEV-13, §5.2)

ADR 0030's EventSource adapter pattern, with the audit trigger's division
of labor — **nudge on append + sweep for completeness**:

- **Nudge on append, best-effort**: after a fresh ledger append commits,
  the configured handler's `nudge/1` receives the full ledger row (the
  event kind in `action`, subject/correlation keys, `process_ref`, provenance,
  data). A failure is logged and swallowed — the record stands, the
  sweep recovers. Simulated rows never nudge (the twin stays out of the
  real machinery); delivery-collapsed retries don't re-nudge.
- **Sweep for completeness**: `Triggers.sweep/3` walks the region's
  commit-order feed from the handler's dispatch cursor (an engine
  checkpoint, keyed `triggers:<handler>.<region>`), nudging every event
  and advancing per event. At-least-once: a failed nudge stops the
  sweep at that event — the cursor stands, the next sweep retries.
  Handlers must be idempotent on the BPMN side (dispatch correlates by
  subject/process_ref).

**No ash_bpmn dependency**: hosts wire the adapter —

```elixir
config :ash_discrete_business_events, :trigger_handler, MyApp.Bpmn.EventSource

defmodule MyApp.Bpmn.EventSource do
  @behaviour AshDiscreteBusinessEvents.Triggers.Handler
  # the ledger row carries the event kind in `action` (an atom)
  def nudge(event), do: MyApp.Bpmn.Runtime.dispatch(event.action, event)
end

# the completeness sweep (the host's periodic job):
AshDiscreteBusinessEvents.Triggers.sweep(MyApp.Platform.Ledger, :us)
```

**Process context as data (§5.2's slots)**: the ledger row carries an
optional `process_ref` — the BPMN-side correlation pointer for
process-relevant events — set by the mapping's `process_key` (a payload
path; the value lands on the canonical output as `:process_ref` and on
the ledger row) or by the caller. Process context beyond the pointer
lands in the row's existing `context` map, as data.

## The honest demo path (§8)

The demo discipline, stated as a rule: **internal event history and
external event history are DIFFERENT sources, labeled as such, and never
merged silently.**

- clinic-demo's revenue/forecast expression reads **internal
  appointment history** — an internal event source, already
  ash_events-logged. That is not BIZEV data and demos must say so.
- BIZEV's external history is the **Salesforce fixture corpus** — every
  external row in a demo traversed the full land → map → ledger path
  (real SourceRecord periods, real ledger rows with provenance). No
  demo ever shows external events that did not traverse the ledger.
- Any surface listing both must label the source (internal vs external
  via the ledger, simulated vs real via BIZEV-10's
  `simulation_runs/1`/twin-shape contract).

Production Salesforce connects only after the fixture path is boring.

## The simulation twin (BIZEV-10)

The simulation twin is **one macro, two modules, two tables**: declaring
`{:ledger, opts}` emits the real ledger AND its `SimulationEvent` twin
(same §1.4 columns; sim rows additionally carry `simulated: true` and a
required `simulation_run` label, set at record time). Simulated events
are structurally unreachable from the real side — the isolation is the
schema, not a filter anyone must remember. The ticket's acceptance
criteria, closed:

- **AC-1 — rebuilds never manufacture history**: real projector
  rebuilds-from-zero read the real ledger's feed only; simulated events
  (even same-kind, same-shape ones) never appear in a rebuilt state.
  Pinned at the data layer *and* at the cache layer.
- **AC-2 — the cache namespace extends the isolation**: simulation
  drains key their checkpoints `sim:<name>.<region>:<run>` — real
  drains key `<name>.<region>` — so a simulation drain's cursor can
  never alias, satisfy, or be satisfied by a real drain's checkpoint on
  the same projector and region, and two simulation runs never share
  one. `sim:` is a reserved prefix for real projector names.
  A projector's `drain_simulation/3` (defined by
  `use AshDiscreteBusinessEvents.Projections`; or `Drain.simulation/4`)
  is the supported entry; the twin feed filters on the run label the rows
  carry.
- **AC-3 — unmistakable by shape, labeled by contract**: the package
  ships no UI, so the "visibly labeled" requirement lands as the
  label/query contract: every twin row carries `simulated: true` +
  `simulation_run`; a row without a run label cannot come from the
  twin, and a row in the real ledger cannot be simulated.
  `AshDiscreteBusinessEvents.simulation_runs/1` is the supported read —
  one map per run (`simulation_run`, `events`, `subjects`,
  first/last observed), for any surface that lists event history.

The regression suite lives in `test/simulation_isolation_test.exs` —
its passing is the closure statement.

**The twin on the host's base.** By default the twin is a bare
`use Ash.Resource` with the two ledger extensions: none of the host's
tenancy, ownership, changes or policies. A host whose ledger stands on
its own base passes that base as `simulation_base: {MyBase, use_opts}`,
and the twin is emitted as `use MyBase, use_opts` — so the host's grant
union governs simulated events as it governs real ones. `use_opts` must
bring both ledger extensions (the twin refuses to compile otherwise);
`simulation_runs/2` takes the read's options for a multitenant twin.
`test/simulation_host_base_test.exs` pins it.

**Simulation projections.** A projector draining the twin can declare
`simulation_projection: true` on
`use AshDiscreteBusinessEvents.Projections` (default false). The option
requires the projection resource to declare `:simulation_run` in its
`grain_fields` and to carry the attribute — the projector refuses to
compile otherwise — so two runs give two projection rows instead of
overwriting each other; the checkpoints are already per run. A
simulation projection drains the twin only: its `drain/2` raises, and
`drain_simulation/3` checks, before processing a batch, that the grain
fn returns the event's `simulation_run` (a wrong grain is a declaration
bug — it raises rather than routing to the DeadLetter).

## Projections (BIZEV-8)

The ledger IS an AshEvents log, so the projector engine drains business
events **unchanged**: `project "opportunity.stage_changed", fn event ->
ops end` — the event kind rides the log's `action`, the subject's
external id rides `record_id`, and the handler sees the full §1.4 row
(region, occurred_at, supersedes_event_id, provenance, sequence, data).

```elixir
defmodule MyApp.Projections.PipelineHistoryProjector do
  use AshDiscreteBusinessEvents.Projections,
    name: "pipeline_history_v1",
    event_log: MyApp.Platform.Ledger,
    projection_resource: MyApp.Projections.PipelineHistory

  grain fn event -> %{region: event.region, subject: event.record_id} end

  project "opportunity.stage_changed", fn event ->
    [{:set, :stage, event.data["to_stage"]}]
  end
end

# drain one region's commit-order feed (idempotent — the checkpoint is
# the cursor; call it from the sync job template):
MyApp.Projections.PipelineHistoryProjector.drain(:us)
```

The projection target is an ordinary `AshEvents.Projections.ProjectionResource`
(`grain_fields`, the ops vocabulary: `{:set, :stage, v}`, `{:increment,
:corrections, n}`, …). **Declare `temporal` on it and the projector's
writes become periods** (§4: canonical projections ARE temporal,
host-side): the drain writes `as_of event.occurred_at` — the source's
truth time — so a late arrival reopens history at the instant the truth
changed, and a correction (an event with `supersedes_event_id`) restates
without rewriting. "Pipeline value of account X at T" is then
`Ash.Query.as_of/2` on the projection.

**Why the package owns the drain** (and the engine's Server does not run
over the ledger): the engine scans the log by GLOBAL id — a silent
cross-region merge (§6) — and selects the origin's columns the ledger
does not carry. `AshDiscreteBusinessEvents.Projections.Drain` drains the
per-region commit-order `feed` (sequence order is commit order per
region), reusing the engine's Projector DSL, ProjectionResource actions,
`Checkpoint` (keyed per projector AND region) and `DeadLetter` verbatim.

**The replay-equivalence gate (the S1-67-family unknown, now closed
positive):** a ledger-driven lifecycle — multiple subjects, stage
progressions, a late arrival, a supersession — drained live, then wiped
and re-drained from scratch, yields **byte-identical periods** (bounds,
content and counters; the write's wall clock differs by design, the
periods do not). Determinism is a property of the engine + feed order,
pinned by test; as-of consumers may rely on rebuilt projections.

## Review discipline

`docs/REVIEW.md` is the checklist every change to this package is reviewed
against. Its first entry rejects hand-rolled validity bookkeeping: any new
`valid_from`/`valid_until` columns on BIZEV resources are a design error —
validity is owned by the temporal extension (raw layer, projections) or
forbidden by mandate (the create-only ledger).

## Installation

```elixir
def deps do
  [
    {:ash_discrete_business_events,
     github: "lukegalea/ash_discrete_business_events"}
  ]
end
```

Requires ash `~> 3.34` and ash_postgres `~> 2.14` (temporal support in tree).
PostgreSQL 18 is the family floor.

## License

MIT — see [LICENSE](LICENSE) and [REUSE.toml](REUSE.toml).
