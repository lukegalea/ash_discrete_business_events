# AshDiscreteBusinessEvents

<!-- SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events> -->
<!-- SPDX-License-Identifier: MIT -->

<!-- package-card:overview:start -->

Keep the history of records from other systems, map them with versioned rules, and record them as events in an append-only, hash-chained ledger on Ash and Postgres.

- **Status:** early. 0.1.0, git only. ash_enterprise records its business-event ledger with it.
- **On the [spectrum](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/08-models-observe-declarations-decide.md#the-spectrum):** a rule, a decision table or a constraint. Mappings are versioned, content-hashed rules that turn a source record into an event; the ledger underneath is substrate.
- **Where it fits:** [the domain map](https://github.com/lukegalea/ash_enterprise/blob/main/docs/DOMAIN-MAP.md).

<!-- package-card:overview:end -->

## The idea in thirty seconds

Declare where records come from and how each one becomes an event:

```elixir
defmodule MyApp.BusinessEvents do
  use AshDiscreteBusinessEvents, domains: [MyApp.BusinessEvents]

  business_events do
    source :salesforce do
      adapter AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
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

## Why one boundary

Records from another system are kept as observed, with their version history (**land**). A versioned rule turns one
into an event (**map**). The event goes into an append-only, hash-chained log that every consumer reads (**ledger**).
A later rule change can then be replayed over what was landed, and every event names the rule that produced it.

## Installation

Not yet on Hex. As git dependencies:

```elixir
def deps do
  [
    {:ash_discrete_business_events, github: "lukegalea/ash_discrete_business_events"},
    # The package needs this fork. Declared here, it also wins over packages that ask for the Hex release.
    {:ash_events, github: "lukegalea/ash_events", branch: "main-no-rollback", override: true}
  ]
end
```

It needs Elixir `~> 1.20`, ash `~> 3.39`, ash_postgres `~> 2.14` and PostgreSQL 18. It also brings in
`ash_events_projections` and `ash_open_lineage` as git dependencies.

`ash_open_lineage` brings `scoped_env` at tag `v0.1.0`. If another package in your app asks for a different tag
(`ash_a2ui` and `ash_agent` do), declare `scoped_env` yourself with `override: true`.

## Works with

<!-- package-card:works-with:start -->

| With | You get | How it arrives | Where they join |
|---|---|---|---|
| `ash_events` | The ledger is an AshEvents event log, with a lock per region so sequence order is commit order. | required dependency | [code](lib/ash_discrete_business_events/ledger/transformers/define_ledger.ex) |
| `ash_events_projections` | Projections folded from the ledger, one region at a time. | required dependency | [code](lib/ash_discrete_business_events/projections/drain.ex) |
| `ash_open_lineage` | OpenLineage run events for each sync, replay and backfill, naming datasets and counts but no values. | required dependency | [code](lib/ash_discrete_business_events/lineage.ex) |
| `ash_mdm` | Matching and survivorship that compare the same keyed digests of emails and phone numbers as the ledger's events. | joined by the host, or by the other package | [code](lib/ash_discrete_business_events/mappings/digest.ex) |

<!-- package-card:works-with:end -->

## What it adds

<!-- package-card:surfaces:start -->

| Surface | Kind |
|---|---|
| [`use AshDiscreteBusinessEvents`](lib/ash_discrete_business_events/extension.ex) | DSL: sources, streams and mappings |
| [`AshDiscreteBusinessEvents.Resources`](lib/ash_discrete_business_events/resources.ex) | resource macros: source record, ledger, mapping version |
| [`AshDiscreteBusinessEvents.Mappings`, `Mappings.Compiler`, `Mappings.Backfill`](lib/ash_discrete_business_events/mappings.ex) | publish, activate, apply and backfill a mapping |
| [`Adapters.Adapter`, `Adapters.SalesforceBulk20`](lib/ash_discrete_business_events/adapters/adapter.ex) | source adapter behaviour and the Salesforce one |
| [`AshDiscreteBusinessEvents.Projections`](lib/ash_discrete_business_events/projections.ex) | projectors over the ledger |
| [`AshDiscreteBusinessEvents.Retention`](lib/ash_discrete_business_events/retention.ex) | purge old raw versions, erase a subject |
| [`mix bizev.verify_chains`](lib/mix/tasks/bizev.verify_chains.ex) | mix task: check the ledger's hash chains |

<!-- package-card:surfaces:end -->

## See it working

<!-- package-card:journeys:start -->

A worked example that CI runs: [`test/salesforce_bulk20_test.exs`](test/salesforce_bulk20_test.exs).

<!-- package-card:journeys:end -->

## What it does not do

<!-- package-card:limits:start -->

- One source adapter ships: Salesforce Bulk API 2.0. Any other source needs an adapter you write.
- No auth client ships. `Adapters.AuthProvider` is a behaviour your app implements.
- The ledger is create-only. You correct an entry by recording a new one that supersedes it.
- It owns no processes and no UI. Syncs, drains and purges are jobs your app schedules.
- It writes no policies. The retention functions run SQL, so no policy guards them: call them from trusted code.
- It needs PostgreSQL 18 and a fork of `ash_events`, which your app must declare with `override: true`.

<!-- package-card:limits:end -->

## Guides

- [The raw layer](docs/guides/raw-layer.md): landing, cursors, region admission, as-of and history reads.
- [The ledger](docs/guides/the-ledger.md): the row, commit order, the hash chain, region reads.
- [Mappings as data](docs/guides/mappings.md): operators, keyed digests, versions, backfill, corrections.
- [The Salesforce adapter](docs/guides/salesforce.md): cursors, filters, deletions, merges, the fixture corpus.
- [Lineage](docs/guides/lineage.md): naming, run ids and parent propagation.
- [Projections and the simulation twin](docs/guides/simulation-and-projections.md): draining the ledger, simulated events.
- [Retention and erasure](docs/guides/retention.md): what a purge deletes, keeps and records.
- [Usage rules](usage-rules.md): rules for coding agents and contributors.

## Development

`mix precommit` compiles with warnings as errors, checks unused locks, formats, runs Credo and runs the tests.
The tests need PostgreSQL 18. [`docs/REVIEW.md`](docs/REVIEW.md) is the checklist each change is reviewed against.

## Licence

MIT: see [LICENSE](LICENSE) and [REUSE.toml](REUSE.toml). The Salesforce fixture data under
`priv/fixtures/salesforce/` is CC0-1.0.
