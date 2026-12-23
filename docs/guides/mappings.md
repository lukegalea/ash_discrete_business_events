<!-- SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events> -->
<!-- SPDX-License-Identifier: MIT -->

# Mappings as data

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
every mapping must extract `occurred_at` — the source's truth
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
  refused from any other (see the guard in [Retention and erasure](retention.md)).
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
declaration order**: the ops are serialized as a *list* — never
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

## Corrections & late arrivals

The rule: **corrections are events; the original is never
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
  period at the correction's own truth instant);
- **as-of reads answer honestly on both sides**: before the truth
  instant the pre-correction value stands unchanged; after it, the
  corrected value.

**Resync after cursor loss**: the operator resets the cursor-as-
data, the full re-sync re-observes everything — identical snapshots
land nothing and record nothing (proven), drifted snapshots land
exactly one new period and exactly one superseding event per restated
truth point. Re-sync can never duplicate (delivery + source idempotency)
and never silently revises (corrections are visible events).
