# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Dsl do
  @moduledoc """
  The `business_events` DSL section: source declarations (the adapter
  boundary) and raw → canonical mapping declarations.

  The vocabulary is deliberately closed and schema-verified — a typo is a
  compile error, not a silently-ignored option. The `mapping` body's
  operator entities land in BIZEV-5; the entity exists now so the surface
  BIZEV-3/4/5 build on is frozen by this slice's tests.
  """

  @auth %Spark.Dsl.Entity{
    name: :auth,
    describe: """
    Declares where authentication for this source lives.

    ADR 0011's ruling, restated where it bites: Nango (or whatever the
    host uses) sits strictly at the *auth edge* — it yields tokens. The
    connection id is never an action argument, and no credential ever
    becomes DSL data here: this declaration names the strategy and the
    provider, the tokens stay with the host's secret machinery.
    """,
    examples: [
      "auth :nango, provider: \"salesforce\""
    ],
    target: AshDiscreteBusinessEvents.Dsl.Source.Auth,
    args: [:strategy],
    schema: [
      strategy: [
        type: :atom,
        doc: "The auth strategy — today `:nango` (ADR 0011: auth edge only)."
      ],
      provider: [
        type: :string,
        doc: "The provider identifier at the auth edge (e.g. `\"salesforce\"`)."
      ]
    ]
  }

  @stream %Spark.Dsl.Entity{
    name: :stream,
    describe: """
    Declares one stream within a source — a unit of landing with its own
    cursor, its own identity namespace, and its own place in the
    SourceRecord identity tuple (`source, stream, external_id, region`).

    Stream-in-the-identity is structural (the E1 known gap, fixed by
    design §1.3): two streams landing the same external id produce two
    distinct records, and no projector-side filtering is needed to tell
    them apart.
    """,
    examples: [
      """
      stream :opportunity do
        select "SELECT Id, Name, StageName, Amount, SystemModstamp, LastModifiedById FROM Opportunity"
      end
      """,
      """
      # deleted and archived rows too (Bulk API 2.0 queryAll); `IsDeleted` must be selected
      stream :task do
        select "SELECT Id, Subject, IsDeleted, SystemModstamp FROM Task"
        query_all true
      end
      """,
      """
      # a static filter, ANDed with the cursor condition; trusted source code, never user input
      stream :won_opportunity do
        select "SELECT Id, Name, Amount, SystemModstamp FROM Opportunity"
        where "StageName = 'Closed Won'"
      end
      """,
      """
      # re-read a wider window for a source that commits late
      stream :opportunity do
        select "SELECT Id, CloseDate, SystemModstamp FROM Opportunity"
        lookback_seconds 600
      end
      """,
      """
      # the first sync brings in two years; later syncs follow the cursor, unwindowed
      stream :opportunity do
        select "SELECT Id, Name, CreatedDate, SystemModstamp FROM Opportunity"
        initial_window "CreatedDate = LAST_N_DAYS:730"
      end
      """,
      """
      # merged-away rows must say so: `merges true` runs as queryAll and needs `MasterRecordId`
      stream :account do
        select "SELECT Id, Name, IsDeleted, MasterRecordId, SystemModstamp FROM Account"
        merges true
      end
      """,
      """
      # one stream of the source decides each record's region (among the source's `region`
      # and `regions`); the others land in `region`
      stream :account do
        select "SELECT Id, Name, BillingCountry, SystemModstamp FROM Account"
        region_resolver {MyApp.Residency, :region_of, []}
      end
      """
    ],
    target: AshDiscreteBusinessEvents.Dsl.Source.Stream,
    args: [:name],
    schema: [
      name: [
        type: :atom,
        doc: "The stream name — the second element of the SourceRecord identity tuple."
      ],
      select: [
        type: :string,
        doc:
          "The adapter's selection declaration (for Bulk API 2.0, the SOQL query, without a " <>
            "WHERE clause; it must select `Id` and `SystemModstamp`, which the cursor uses). " <>
            "Adapter-dependent; the Salesforce adapter (BIZEV-7) requires it."
      ],
      where: [
        type: :string,
        doc:
          "A static condition on the stream's rows (for Bulk API 2.0, a SOQL condition such " <>
            "as `\"StageName = 'Closed Won'\"`). The adapter writes it in parentheses and " <>
            "combines it with the cursor condition by `AND`: `WHERE (<where>) AND (<cursor>)`, " <>
            "or `WHERE (<where>)` before there is a cursor. It applies to EVERY sync, so it must " <>
            "not be relative to the clock: a permanent `\"CreatedDate = LAST_N_DAYS:730\"` " <>
            "slides with each run, so a record that ages out is never read again (an edit to it " <>
            "never lands) and what the stream holds depends on when each run happened, not on " <>
            "the source's history; a re-sync from an earlier cursor lands a different set. " <>
            "Bound the first sync with `initial_window` instead. It is TRUSTED SOURCE CODE, " <>
            "spliced into the query verbatim: write it in the DSL, never build it from user " <>
            "input or runtime values."
      ],
      initial_window: [
        type: :string,
        doc:
          "A condition applied only while the stream has no cursor position: the first " <>
            "sync's backfill (for Bulk API 2.0, a SOQL condition such as " <>
            "`\"CreatedDate = LAST_N_DAYS:730\"`, ANDed after `where`). It holds for every " <>
            "batch of that backfill, across runs, until a batch catches up; that batch's " <>
            "cursor always carries a position (an empty backfill resumes from the query's " <>
            "start, less `lookback_seconds`), so later syncs are incremental from the cursor " <>
            "and unwindowed, and a record outside the window lands as soon as it changes. A " <>
            "re-sync from a `nil` cursor is windowed again: it does not see records outside " <>
            "the window, so a record that had already landed and was deleted since stays live " <>
            "in the raw layer. For a repair re-sync that must see everything, run " <>
            "`Adapters.Sync.run/1` with `initial_window: false`. The adapter must support it " <>
            "(`supports_initial_window?/0`), or the host does not compile. TRUSTED SOURCE " <>
            "CODE, spliced verbatim like `where`."
      ],
      query_all: [
        type: :boolean,
        default: false,
        doc:
          "Also return rows the source reports as deleted or archived. For Bulk API 2.0 " <>
            "this runs the job as `queryAll` instead of `query`. A deleted row lands as a " <>
            "new version of its source record, carrying the source's deletion flag " <>
            "(`IsDeleted`), which the `select` must therefore include, and the standard " <>
            "marker `source_metadata[\"deleted\"] = true`. It is never a hard delete. " <>
            "Default `false`: a plain `query` (`merges true` implies `query_all`)."
      ],
      merges: [
        type: :boolean,
        default: false,
        doc:
          "The stream's rows can be merged at the source (Salesforce: the losing record is " <>
            "deleted and its `MasterRecordId` names the survivor), and a merged-away row must " <>
            "land as a merge (the `merged_into` marker next to the deletion marker), never " <>
            "as a plain deletion. Implies `query_all` (a merged-away row is a deleted row). " <>
            "Compile-time checked: its adapter must report merges (`merged_into/2`), and the " <>
            "adapter's own check applies (Bulk API 2.0: the `select` must name " <>
            "`MasterRecordId`, exactly so cased). A batch whose rows lack the field is refused " <>
            "before it lands. Default `false`: nothing is checked, and a merge is marked only " <>
            "when the row carries the field."
      ],
      region_resolver: [
        type: :mfa,
        doc:
          "This stream's region resolver, winning over the source's (same contract as the " <>
            "source's `region_resolver`). Lets one stream decide each record's region while " <>
            "the source's other streams land in `region`, without splitting the stream into a " <>
            "second source (the source name is part of every downstream identity). It narrows " <>
            "its own answers; admission checks each against the source's `region` and " <>
            "`regions`."
      ],
      lookback_seconds: [
        type: :non_neg_integer,
        default: 300,
        doc:
          "How far the cursor reaches back, in seconds. A batch that caught up resumes from " <>
            "its largest cursor value (`SystemModstamp`) less this, not strictly after it: a " <>
            "row committed after the query's snapshot with a stamp at or below that value is " <>
            "fetched by the next run. Landing is idempotent, so the overlap writes nothing. " <>
            "Set it above the source's longest commit delay; `0` resumes strictly after the " <>
            "largest value. Default 300."
      ]
    ]
  }

  @source %Spark.Dsl.Entity{
    name: :source,
    describe: """
    Declares an external source at the adapter boundary.

    Declarations only — execution lives in the job templates (BIZEV-6/7).
    What a source declaration pins today: which adapter serves it, where
    auth lives, what the cursor strategy is, which region it admits into,
    and its streams. Region is required and first-class (§6): admission
    targets, hash chains, commit-order sequences and feed cursors are all
    per-region, so a source without a region has no honest place to land.

    A source is one region unless a `region_resolver` applies: then each
    record's region comes from the resolver, called with the raw row, and
    must be `region` or one of `regions`. A row the resolver refuses, or
    resolves to a region the source does not allow, is refused and
    reported, never landed under a default. `region_resolver` is declared
    on the source (every stream) or on a stream (that stream only; it
    wins over the source's). `regions` are the source's alone: every
    resolver's answer is checked against them.
    """,
    examples: [
      """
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
      """,
      """
      # one source, a region per record: code, not data
      source :salesforce do
        adapter AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
        auth :nango, provider: "salesforce"
        cursor :system_modstamp
        region :us
        regions [:ca]
        region_resolver {MyApp.Residency, :region_of, []}

        stream :account do
          select "SELECT Id, Name, BillingCountry, SystemModstamp FROM Account"
        end
      end
      """,
      """
      # one source, one stream resolved per record; the other streams land in :us
      source :salesforce do
        adapter AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
        auth :nango, provider: "salesforce"
        cursor :system_modstamp
        region :us
        regions [:ca]

        stream :account do
          select "SELECT Id, Name, BillingCountry, SystemModstamp FROM Account"
          region_resolver {MyApp.Residency, :region_of, []}
        end

        stream :opportunity do
          select "SELECT Id, Name, AccountId, SystemModstamp FROM Opportunity"
        end
      end
      """
    ],
    target: AshDiscreteBusinessEvents.Dsl.Source,
    args: [:name],
    entities: [
      auth: [@auth],
      streams: [@stream]
    ],
    schema: [
      name: [
        type: :atom,
        doc: "The source name — the first element of the SourceRecord identity tuple."
      ],
      adapter: [
        type: {:behaviour, AshDiscreteBusinessEvents.Adapters.Adapter},
        doc:
          "The module implementing `AshDiscreteBusinessEvents.Adapters.Adapter` that " <>
            "serves this source. The behaviour's callbacks land with the first real " <>
            "adapter (BIZEV-7, Salesforce Bulk API 2.0); declaring the boundary now " <>
            "keeps declarations honest before implementations exist."
      ],
      cursor: [
        type: :atom,
        doc:
          "The cursor strategy — what advances the source's position (for Salesforce " <>
            "Bulk API 2.0, `:system_modstamp`). Cursors are data: they live on " <>
            "SourceRecord rows and sync-run records, never in job args (§2)."
      ],
      region: [
        type: :atom,
        required: true,
        doc:
          "The region this source admits into — the admission target and the feed " <>
            "partition. CA and US never merge silently (§6): per-region chains, " <>
            "locks, sequences and cursors all key off this. Without a `region_resolver` " <>
            "(the source's or the stream's) every record of the stream lands here."
      ],
      regions: [
        type: {:list, :atom},
        default: [],
        doc:
          "Further regions a `region_resolver` (the source's or a stream's) may admit a " <>
            "record into, besides `region`. Declaring them when no resolver can use them " <>
            "(none on the source, nor on any stream) is a compile error."
      ],
      region_resolver: [
        type: :mfa,
        doc:
          "Resolves each record's region: `{module, function, args}`, called as " <>
            "`apply(module, function, [raw_row | args])` with the raw row (a map of the " <>
            "source's field names to the values it sent). It returns `{:ok, region}` for " <>
            "`region` or one of `regions`, or `{:error, reason}`. A row it refuses, or " <>
            "resolves to a region the source does not allow, is refused and reported in the " <>
            "sync summary's `refused`, never landed under a default. Code, not data: the " <>
            "function lives in the host. A stream's own `region_resolver` wins over this " <>
            "one. Without either, every record lands in `region`."
      ],
      rate_budget: [
        type: :keyword_list,
        default: [],
        doc:
          "Advisory budget data surfaced to operators (e.g. `[daily: 250_000]` for " <>
            "the Salesforce daily API budget). The sync job FAILs visibly when a " <>
            "budget is exhausted — the feed pauses, it does not degrade (§7)."
      ]
    ]
  }

  @mapping %Spark.Dsl.Entity{
    name: :mapping,
    describe: """
    Declares a raw → canonical mapping: one event kind's rule for turning
    a SourceRecord observation into a ledger event.

    Every mapping declaration compiles to a content-hashed, versioned
    artifact (draft → validate → activate — the ash_decisions snapshot
    pattern), and the hash rides every ledger row the rule produces as
    provenance, so the mapping that produced any event is
    reconstructable from the row alone. The hash covers the operators in
    DECLARATION ORDER (ora-3 §13.3): the order of the rules is part of
    the rule.

    The body's vocabulary is closed (§5.3, the ash_strangler shape —
    deterministic and provenance-carrying, forward-only, replay-checked):
    `map`, `decode`, `coalesce`, `concat`, `constant`, `digest` (a keyed
    HMAC of a payload value, for contact points that must be comparable
    but never readable) and `unmapped_because` (refusal-by-name). Redundant operators are refused
    BY NAME at compile time; every mapping must extract `occurred_at`
    (source truth time) from the payload — the occurred-vs-observed
    discipline is compiler-enforced, not convention.
    """,
    examples: [
      """
      mapping :opportunity_stage_changed do
        source {:salesforce, :opportunity}

        map :stage, from: "StageName", type: :string
        map :amount, from: "Amount", type: :integer
        map :occurred_at, from: "SystemModstamp", type: :utc_datetime_usec

        decode :stage_bucket, from: "StageName",
          cases: %{"Prospecting" => "early", "Negotiation" => "late"}

        coalesce :close_date, from: ["CloseDate", "ExpectedCloseDate"]
        concat :label, from: ["Name", "StageName"], separator: " / "
        constant :source_system, value: "salesforce"

        digest :contact_email_digest, from: "ContactEmail", normalize: :email

        unmapped_because :owner_email, "PII — kept out of canonical events (§9.5)"
      end
      """,
      """
      # blockless form — `source` as a keyword option. Note: a keyword list
      # before a do-block parses as a third macro argument, which Spark
      # entity macros cannot receive, so `source: {...}` and a block cannot
      # combine in one declaration (Elixir grammar, not a choice).
      mapping :opportunity_stage_changed, source: {:salesforce, :opportunity}
      """
    ],
    target: AshDiscreteBusinessEvents.Dsl.Mapping,
    args: [:name],
    entities: [
      ops: [
        AshDiscreteBusinessEvents.Dsl.Mapping.Ops.map(),
        AshDiscreteBusinessEvents.Dsl.Mapping.Ops.decode(),
        AshDiscreteBusinessEvents.Dsl.Mapping.Ops.coalesce(),
        AshDiscreteBusinessEvents.Dsl.Mapping.Ops.concat(),
        AshDiscreteBusinessEvents.Dsl.Mapping.Ops.constant(),
        AshDiscreteBusinessEvents.Dsl.Mapping.Ops.digest(),
        AshDiscreteBusinessEvents.Dsl.Mapping.Ops.unmapped_because()
      ]
    ],
    schema: [
      name: [
        type: :atom,
        doc:
          "The mapping name — the `mapping_name` provenance pointer on every ledger " <>
            "row the rule produces, and the event kind the rule emits."
      ],
      source: [
        type: {:tuple, [:atom, :atom]},
        required: true,
        doc:
          "The `{source_name, stream_name}` this mapping reads from. Both halves " <>
            "must name a declared source and stream (compiler-verified)."
      ],
      classify_with: [
        type: :atom,
        doc:
          "Optional: a module implementing `AshDiscreteBusinessEvents.Mappings.Classifier` " <>
            "— the classification seam (§5.3). An ash_decisions DMN table behind this " <>
            "behaviour is the host's wiring; the package ships the seam and a behaviour, " <>
            "never the dependency. It may emit, override the event kind, or skip with a " <>
            "reason."
      ],
      process_key: [
        type: :string,
        doc:
          "Optional: the payload path whose value is the process correlation key (§5.2) — " <>
            "the BPMN-side pointer carried on the ledger row's `process_ref` for events " <>
            "that are process-relevant (opportunity closed → fulfillment process). The " <>
            "value lands as data on the canonical output (`:process_ref`); this package " <>
            "never opens it."
      ]
    ]
  }

  @business_events %Spark.Dsl.Section{
    name: :business_events,
    describe: """
    Declares the sources, streams and mappings this host serves — the
    adapter boundary and the raw → canonical rules, as data.

    Sections in play: `source` (with nested `auth` and `stream`) and
    `mapping` (one per event kind). Two resource-macro entry points —
    `use AshDiscreteBusinessEvents.Resources, :source_record` / `:ledger` —
    instantiate the resources on the host's own base; see
    `AshDiscreteBusinessEvents.Resources`.
    """,
    examples: [
      """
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

        # Block form — hosts copy this example first, so it must compile
        # as shown. (ora-3 §13: a keyword list before a do-block parses as
        # a third macro argument, which Spark entity macros cannot
        # receive — the combined `mapping :name, source: {...} do ... end`
        # form does not compile.)
        mapping :opportunity_stage_changed do
          source {:salesforce, :opportunity}
          # closed operator vocabulary, §5.3
        end
      end
      """
    ],
    entities: [
      @source,
      @mapping
    ]
  }

  @doc false
  def business_events, do: @business_events
end
