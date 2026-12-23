<!-- SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events> -->
<!-- SPDX-License-Identifier: MIT -->

# Projections and the simulation twin

## Projections

The ledger IS an AshEvents log, so the projector engine drains business
events **unchanged**: `project "opportunity.stage_changed", fn event ->
ops end` — the event kind rides the log's `action`, the subject's
external id rides `record_id`, and the handler sees the full ledger row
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
writes become periods** (canonical projections ARE temporal,
host-side): the drain writes `as_of event.occurred_at` — the source's
truth time — so a late arrival reopens history at the instant the truth
changed, and a correction (an event with `supersedes_event_id`) restates
without rewriting. "Pipeline value of account X at T" is then
`Ash.Query.as_of/2` on the projection.

**Why the package owns the drain** (and the engine's Server does not run
over the ledger): the engine scans the log by GLOBAL id — a silent
cross-region merge — and selects the origin's columns the ledger
does not carry. `AshDiscreteBusinessEvents.Projections.Drain` drains the
per-region commit-order `feed` (sequence order is commit order per
region), reusing the engine's Projector DSL, ProjectionResource actions,
`Checkpoint` (keyed per projector AND region) and `DeadLetter` verbatim.

**The replay-equivalence gate:** a ledger-driven lifecycle — multiple subjects, stage
progressions, a late arrival, a supersession — drained live, then wiped
and re-drained from scratch, yields **byte-identical periods** (bounds,
content and counters; the write's wall clock differs by design, the
periods do not). Determinism is a property of the engine + feed order,
pinned by test; as-of consumers may rely on rebuilt projections.

## The simulation twin

The simulation twin is **one macro, two modules, two tables**: declaring
`{:ledger, opts}` emits the real ledger AND its `SimulationEvent` twin
(same columns; sim rows additionally carry `simulated: true` and a
required `simulation_run` label, set at record time). Simulated events
are structurally unreachable from the real side — the isolation is the
schema, not a filter anyone must remember. Three properties hold:

- **Rebuilds never manufacture history**: real projector
  rebuilds-from-zero read the real ledger's feed only; simulated events
  (even same-kind, same-shape ones) never appear in a rebuilt state.
  Pinned at the data layer *and* at the cache layer.
- **The cache namespace extends the isolation**: simulation
  drains key their checkpoints `sim:<name>.<region>:<run>` — real
  drains key `<name>.<region>` — so a simulation drain's cursor can
  never alias, satisfy, or be satisfied by a real drain's checkpoint on
  the same projector and region, and two simulation runs never share
  one. `sim:` is a reserved prefix for real projector names.
  A projector's `drain_simulation/3` (defined by
  `use AshDiscreteBusinessEvents.Projections`; or `Drain.simulation/4`)
  is the supported entry; the twin feed filters on the run label the rows
  carry.
- **Unmistakable by shape, labeled by contract**: the package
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

## Process context as data

The ledger row carries an optional `process_ref` — the BPMN-side
correlation pointer for process-relevant events — set by the mapping's
`process_key` (a payload path; the value lands on the canonical output
as `:process_ref` and on the ledger row) or by the caller. Process context beyond the pointer
lands in the row's existing `context` map, as data.

## Labelling history in demos

The demo discipline, stated as a rule: **internal event history and
external event history are DIFFERENT sources, labeled as such, and never
merged silently.**

- A host's own event history (already ash_events-logged) is an
  **internal** source. It is not this package's data and demos must say so.
- This package's external history is the **Salesforce fixture corpus** — every
  external row in a demo traversed the full land → map → ledger path
  (real SourceRecord periods, real ledger rows with provenance). No
  demo ever shows external events that did not traverse the ledger.
- Any surface listing both must label the source (internal vs external
  via the ledger, simulated vs real via the
  `simulation_runs/1`/twin-shape contract).

Production Salesforce connects only after the fixture path is boring.
