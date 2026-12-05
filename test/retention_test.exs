# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ast-forks/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.RetentionTest do
  @moduledoc """
  Retention & GDPR for the raw layer (§9 risk 5): purging ended versions
  in batches (never a current version, never with a future cutoff; a
  tombstone first), the index's name, erasure-as-event
  (ledger tombstones, structural facts only), and the PII lint.
  Explicitly does NOT resolve ADR 0024 platform-wide.
  """

  use ExUnit.Case, async: false

  require Ash.Query

  alias AshDiscreteBusinessEvents.Fixtures.{Ledger, Observations, SourceRecord}

  alias AshDiscreteBusinessEvents.Info
  alias AshDiscreteBusinessEvents.Retention
  alias AshDiscreteBusinessEvents.Test.Repo

  @moduletag :db

  @cutoff ~U[2025-01-01 00:00:00.000000Z]

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo)

    :ok
  end

  # ── purging ended versions ─────────────────────────────────────────────

  describe "purge_ended_before" do
    test "an unchanged record first seen long ago keeps its current version" do
      id = Observations.external_id()
      land!(id, ~U[2016-03-01 00:00:00Z], "Qualification")

      assert {:ok, %{deleted: 0, batches: 0}} =
               Retention.purge_ended_before(SourceRecord, DateTime.utc_now(),
                 ledger: Ledger,
                 region: :us
               )

      assert periods(id) == [{~U[2016-03-01 00:00:00.000000Z], nil}]

      assert %{raw_payload: %{"StageName" => "Qualification"}} =
               SourceRecord.by_identity!(:salesforce, :opportunity, id, :us)

      # Nothing to delete: nothing deleted and no tombstone.
      assert Ledger.by_subject!(:us, "source_records") == []
    end

    test "deletes the versions that ended before the cutoff and keeps the rest" do
      ids = seed!()

      assert Retention.purged_before(SourceRecord, Ledger, :us) == nil

      assert {:ok, %{deleted: 3, batches: 1}} =
               Retention.purge_ended_before(SourceRecord, @cutoff, ledger: Ledger, region: :us)

      assert periods_of(ids) == expected_after_purge()

      # The cutoff is readable back, in the purged region only.
      assert Retention.purged_before(SourceRecord, Ledger, :us) == @cutoff
      assert Retention.purged_before(SourceRecord, Ledger, :ca) == nil

      # The tombstone: structural facts only.
      assert [tombstone] = Ledger.by_subject!(:us, "source_records")
      assert tombstone.action == :"retention.versions_purged"

      assert tombstone.data == %{
               "table" => "source_records",
               "region" => "us",
               "ended_before" => "2025-01-01T00:00:00.000000Z"
             }

      # A second run finds nothing: no deletion, no second tombstone.
      assert {:ok, %{deleted: 0, batches: 0}} =
               Retention.purge_ended_before(SourceRecord, @cutoff, ledger: Ledger, region: :us)

      assert [_one] = Ledger.by_subject!(:us, "source_records")
    end

    test "batch_size: 1 gives the same result, one row per batch" do
      ids = seed!()

      assert {:ok, %{deleted: 3, batches: 3}} =
               Retention.purge_ended_before(SourceRecord, @cutoff,
                 ledger: Ledger,
                 region: :us,
                 batch_size: 1
               )

      assert periods_of(ids) == expected_after_purge()
    end

    test "another region is untouched" do
      ca = Observations.external_id()
      land!(ca, ~U[2019-01-01 00:00:00Z], "Qualification", region: :ca, residency_tag: "ca")
      land!(ca, ~U[2020-01-01 00:00:00Z], "Proposal", region: :ca, residency_tag: "ca")
      us = Observations.external_id()
      land!(us, ~U[2019-01-01 00:00:00Z], "Qualification")
      land!(us, ~U[2020-01-01 00:00:00Z], "Proposal")

      assert {:ok, %{deleted: 1, batches: 1}} =
               Retention.purge_ended_before(SourceRecord, @cutoff, ledger: Ledger, region: :us)

      assert periods(us) == [{~U[2020-01-01 00:00:00.000000Z], nil}]
      assert length(periods(ca)) == 2
      assert Ledger.by_subject!(:ca, "source_records") == []

      assert {:ok, %{deleted: 1, batches: 1}} =
               Retention.purge_ended_before(SourceRecord, @cutoff, ledger: Ledger, region: :ca)

      assert periods(ca) == [{~U[2020-01-01 00:00:00.000000Z], nil}]
    end

    test "a refused tombstone deletes nothing" do
      id = Observations.external_id()
      land!(id, ~U[2019-01-01 00:00:00Z], "Qualification")
      land!(id, ~U[2020-01-01 00:00:00Z], "Proposal")

      # The fixture ledger refuses a blocked actor at the append.
      assert_raise Ash.Error.Forbidden, fn ->
        Retention.purge_ended_before(SourceRecord, @cutoff,
          ledger: Ledger,
          region: :us,
          record_opts: [actor: %{blocked?: true}]
        )
      end

      assert length(periods(id)) == 2
    end

    test "refuses missing and invalid options" do
      assert {:error, {:missing_option, :ledger}} =
               Retention.purge_ended_before(SourceRecord, @cutoff, region: :us)

      assert {:error, {:missing_option, :region}} =
               Retention.purge_ended_before(SourceRecord, @cutoff, ledger: Ledger)

      assert_raise ArgumentError, ~r/batch_size/, fn ->
        Retention.purge_ended_before(SourceRecord, @cutoff,
          ledger: Ledger,
          region: :us,
          batch_size: 0
        )
      end

      assert_raise ArgumentError, ~r/DateTime/, fn ->
        Retention.purge_ended_before(SourceRecord, ~D[2025-01-01], ledger: Ledger, region: :us)
      end
    end

    test "refuses a cutoff in the future and deletes nothing" do
      id = Observations.external_id()
      land!(id, ~U[2019-01-01 00:00:00Z], "Qualification")
      land!(id, ~U[2020-01-01 00:00:00Z], "Proposal")

      # A year ahead instead of a year back would take every ended version.
      future = DateTime.add(DateTime.utc_now(), 365, :day)

      assert_raise ArgumentError, ~r/must not be in the future/, fn ->
        Retention.purge_ended_before(SourceRecord, future, ledger: Ledger, region: :us)
      end

      assert length(periods(id)) == 2
      assert Ledger.by_subject!(:us, "source_records") == []
      assert Retention.purged_before(SourceRecord, Ledger, :us) == nil
    end

    test "the ended-versions index serves the purge's predicate" do
      # Enough ended versions, in two regions, for the planner to choose
      # between the indexes on cost rather than on empty-table defaults.
      Repo.query!("""
      INSERT INTO source_records
        (source, stream, external_id, region, residency_tag, raw_payload, fetched_at, valid_at)
      SELECT 'salesforce', 'opportunity', 'index-' || g, r, r, '{}'::jsonb, t, tstzrange(t, t + interval '1 day')
      FROM generate_series(1, 5000) AS g,
           LATERAL (SELECT CASE WHEN g % 2 = 0 THEN 'us' ELSE 'ca' END AS r,
                           timestamptz '2015-01-01 00:00:00+00' + g * interval '1 day' AS t) AS v
      """)

      Repo.query!("ANALYZE source_records")

      %{rows: plan} =
        Repo.query!(
          "EXPLAIN SELECT id, valid_at FROM source_records " <>
            "WHERE region = $1 AND NOT upper_inf(valid_at) AND upper(valid_at) < $2",
          ["us", ~U[2015-02-01 00:00:00Z]]
        )

      assert plan |> List.flatten() |> Enum.join("\n") =~ "source_records_ended_versions_index"
    end
  end

  # ── the ended-versions index's name ────────────────────────────────────

  describe "the ended-versions index" do
    test "is named after the table the macro is given, and built concurrently" do
      assert [index] = AshPostgres.DataLayer.Info.custom_indexes(SourceRecord)
      assert index.name == "source_records_ended_versions_index"
      assert index.concurrently

      module =
        compile_source_record!(RawRecord, {:source_record, table: "raw_records"}, "raw_records")

      assert [%{name: "raw_records_ended_versions_index", concurrently: true}] =
               AshPostgres.DataLayer.Info.custom_indexes(module)
    end

    test "a table other than the one named to the macro refuses to compile" do
      assert_raise ArgumentError, ~r/source_record, table: "raw_records"/, fn ->
        compile_source_record!(Mismatched, :source_record, "raw_records")
      end
    end
  end

  # A SourceRecord compiled at runtime (never migrated, in no domain). The
  # protocol-consolidation warning a runtime-compiled resource prints is
  # captured.
  defp compile_source_record!(name, macro_arg, table) do
    module = Module.concat(__MODULE__, name)

    quoted =
      quote do
        defmodule unquote(module) do
          use Ash.Resource,
            data_layer: AshPostgres.DataLayer,
            validate_domain_inclusion?: false

          use AshDiscreteBusinessEvents.Resources, unquote(macro_arg)

          postgres do
            table unquote(table)
            repo AshDiscreteBusinessEvents.Test.Repo
            migrate? false
          end
        end
      end

    ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_quoted(quoted) end)
    module
  end

  # ── erasure-as-event ───────────────────────────────────────────────────

  describe "erase_subject" do
    test "tombstones first, deletes the raw rows, and the ledger row stays" do
      subject = "retention-erase-1"

      _ =
        SourceRecord.land!(%{
          source: :salesforce,
          stream: :opportunity,
          external_id: subject,
          region: :us,
          residency_tag: "us",
          raw_payload: %{"email" => "victim@example.com", "stage" => "Proposal"},
          source_metadata: %{"adapter" => "retention-test"},
          cursor: %{"system_modstamp" => "2026-10-01T00:00:00+0000"},
          fetched_at: ~U[2026-10-01 10:00:00Z]
        })

      _ =
        SourceRecord.land!(%{
          source: :salesforce,
          stream: :opportunity,
          external_id: subject,
          region: :us,
          residency_tag: "us",
          raw_payload: %{"email" => "victim@example.com", "stage" => "Won"},
          source_metadata: %{"adapter" => "retention-test"},
          cursor: %{"system_modstamp" => "2026-10-02T00:00:00+0000"},
          fetched_at: ~U[2026-10-02 10:00:00Z]
        })

      # A REAL ledger event for the subject (PII-minimal canonical data).
      real_event =
        Ledger.record!(%{
          event_kind: :"opportunity.stage_changed",
          region: :us,
          residency_tag: "us",
          subject_type: "crm.opportunity",
          subject_external_id: subject,
          occurred_at: ~U[2026-10-01 10:00:00Z],
          provenance: %{
            "mapping_name" => "opportunity_stage_changed",
            "mapping_version_hash" => "abcdef12",
            "source_record_id" => nil
          },
          data: %{"stage" => "Proposal"}
        })

      assert {:ok, %{deleted: 2}} =
               Retention.erase_subject(SourceRecord, Ledger, :us, subject)

      # The raw rows are GONE…
      raws =
        SourceRecord
        |> Ash.Query.filter(external_id == ^subject)
        |> Ash.read!(authorize?: false)

      assert raws == []

      # …the tombstone stands (the ledger's native answer to GDPR)…
      tombstone =
        Ledger.by_subject!(:us, subject)
        |> Enum.find(&(&1.action == :"retention.subject_erased"))

      assert tombstone.action == :"retention.subject_erased"
      assert tombstone.data == %{"subject" => subject, "region" => "us"}

      # …and the REAL ledger event stays: its canonical data is
      # PII-minimal by design (BIZEV-5's mapping rules).
      kept =
        Ledger.by_subject!(:us, subject)
        |> Enum.find(&(&1.id == real_event.id))

      assert kept.data["stage"] == "Proposal"
    end

    test "re-sync after erasure re-lands as NEW history — never a resurrection" do
      subject = "retention-erase-2"

      _ =
        SourceRecord.land!(%{
          source: :salesforce,
          stream: :opportunity,
          external_id: subject,
          region: :us,
          residency_tag: "us",
          raw_payload: %{"stage" => "Proposal"},
          source_metadata: %{"adapter" => "retention-test"},
          cursor: %{"system_modstamp" => "2026-10-01T00:00:00+0000"},
          fetched_at: ~U[2026-10-01 10:00:00Z]
        })

      assert {:ok, %{deleted: 1}} = Retention.erase_subject(SourceRecord, Ledger, :us, subject)

      # The next sync re-observes the subject's CURRENT source state — as
      # a fresh observation at the fetch instant. The erased instants do
      # not come back.
      relanded =
        SourceRecord.land!(%{
          source: :salesforce,
          stream: :opportunity,
          external_id: subject,
          region: :us,
          residency_tag: "us",
          raw_payload: %{"stage" => "Proposal"},
          source_metadata: %{"adapter" => "retention-test"},
          cursor: %{"system_modstamp" => "2026-10-05T00:00:00+0000"},
          fetched_at: ~U[2026-10-05 10:00:00Z]
        })

      assert relanded.valid_at.lower == ~U[2026-10-05 10:00:00.000000Z]

      # The as-of read BEFORE the re-landing answers honestly: the
      # subject's earlier history is erased, not archived.
      historical =
        SourceRecord
        |> Ash.Query.filter(external_id == ^subject)
        |> Ash.Query.as_of(~U[2026-10-02 12:00:00Z])
        |> Ash.read!(authorize?: false)

      assert historical == []
    end

    test "the host's context and record opts reach the tombstone" do
      subject = "retention-erase-3"

      _ =
        SourceRecord.land!(%{
          source: :salesforce,
          stream: :opportunity,
          external_id: subject,
          region: :us,
          residency_tag: "us",
          raw_payload: %{"stage" => "Proposal"},
          source_metadata: %{"adapter" => "retention-test"},
          cursor: %{"system_modstamp" => "2026-10-01T00:00:00+0000"},
          fetched_at: ~U[2026-10-01 10:00:00Z]
        })

      # The fixture ledger refuses a blocked actor at the append: the
      # record opts reach the tombstone's record, and since the tombstone
      # is recorded FIRST, a refused tombstone deletes nothing.
      assert_raise Ash.Error.Forbidden, fn ->
        Retention.erase_subject(SourceRecord, Ledger, :us, subject,
          record_opts: [actor: %{blocked?: true}]
        )
      end

      assert [_still_there] =
               SourceRecord
               |> Ash.Query.filter(external_id == ^subject)
               |> Ash.read!(authorize?: false)

      assert {:ok, %{deleted: 1}} =
               Retention.erase_subject(SourceRecord, Ledger, :us, subject,
                 context: %{"owner" => "host-owner"},
                 residency_tag: "us-east",
                 record_opts: [actor: %{blocked?: true}, authorize?: false]
               )

      tombstone =
        Ledger.by_subject!(:us, subject)
        |> Enum.find(&(&1.action == :"retention.subject_erased"))

      assert tombstone.context == %{"owner" => "host-owner"}
      assert tombstone.residency_tag == "us-east"
    end
  end

  describe "tombstone/5" do
    test "is the tombstone's record input, as data" do
      assert Retention.tombstone(:"retention.subject_erased", :us, "subject-1", %{"n" => 1},
               occurred_at: ~U[2026-10-18 00:00:00Z],
               context: %{"owner" => "o"},
               delivery_key: "erased:subject-1"
             ) == %{
               event_kind: :"retention.subject_erased",
               region: :us,
               residency_tag: "us",
               subject_type: "retention",
               subject_external_id: "subject-1",
               occurred_at: ~U[2026-10-18 00:00:00Z],
               provenance: %{
                 "mapping_name" => "retention",
                 "mapping_version_hash" => "retention",
                 "source_record_id" => nil
               },
               data: %{"n" => 1},
               context: %{"owner" => "o"},
               delivery_key: "erased:subject-1"
             }

      assert Retention.tombstone_kinds() == [
               :"retention.versions_purged",
               :"retention.subject_erased"
             ]
    end

    test "refuses a kind that is not a tombstone" do
      # Read at run time, so the type checker does not flag the deliberate
      # mismatch at compile time.
      kind = Process.get(:not_a_tombstone, :"opportunity.stage_changed")

      assert_raise FunctionClauseError, fn ->
        Retention.tombstone(kind, :us, "s", %{})
      end
    end
  end

  # ── the PII lint ───────────────────────────────────────────────────────

  describe "the mapping PII lint" do
    test "an obvious PII canonical target is refused at compile time" do
      assert_raise Spark.Error.DslError, ~r/looks like direct personal data/, fn ->
        defmodule Host.PiiMapping do
          use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

          business_events do
            source :s do
              region(:us)
              stream(:t)
            end

            mapping :pii_leak do
              source {:s, :t}

              map(:email, from: "Email", type: :string)
              map(:occurred_at, from: "At", type: :utc_datetime_usec)
            end
          end
        end
      end
    end

    test "unmapped_because remains the documented way to name a PII gap" do
      defmodule Host.UnmappedPii do
        use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

        business_events do
          source :s do
            region(:us)
            stream(:t)
          end

          mapping :honest do
            source {:s, :t}

            map(:stage, from: "Stage", type: :string)
            map(:occurred_at, from: "At", type: :utc_datetime_usec)

            unmapped_because(:owner_email, "PII — raw layer only (§9 risk 5)")
          end
        end
      end

      mapping = Info.mapping(Host.UnmappedPii, :honest)
      assert Enum.any?(mapping.ops, &(&1.target == :owner_email))
    end
  end

  # ── purge fixtures ─────────────────────────────────────────────────────

  defp land!(external_id, fetched_at, stage, overrides \\ []) do
    Observations.land!(
      [external_id: external_id, raw_payload: %{"StageName" => stage}, fetched_at: fetched_at] ++
        overrides
    )
  end

  # One record per case, all in :us. Before @cutoff (2025-01-01) three
  # versions ended: `changed`'s first, `deleted`'s first and
  # `closed_old`'s only one.
  defp seed! do
    ids =
      Map.new(
        [:unchanged, :changed, :at_cutoff, :deleted, :closed_old, :closed_recent],
        &{&1, Observations.external_id()}
      )

    # First seen long ago and never changed: its only version is current.
    land!(ids.unchanged, ~U[2018-01-01 00:00:00Z], "Qualification")

    land!(ids.changed, ~U[2019-01-01 00:00:00Z], "Qualification")
    land!(ids.changed, ~U[2020-06-01 00:00:00Z], "Proposal")
    land!(ids.changed, ~U[2025-06-01 00:00:00Z], "Closed Won")

    # The first version ends at the cutoff, not before it.
    land!(ids.at_cutoff, ~U[2024-01-01 00:00:00Z], "Qualification")
    land!(ids.at_cutoff, @cutoff, "Proposal")

    # Deleted at the source: the version with the deletion marker is the
    # current one, open-ended.
    land!(ids.deleted, ~U[2019-03-01 00:00:00Z], "Qualification")

    land!(ids.deleted, ~U[2020-03-01 00:00:00Z], "Qualification",
      raw_payload: %{"StageName" => "Qualification", "IsDeleted" => "true"},
      source_metadata: %{"adapter" => "bulk20", "deleted" => true}
    )

    # Closed without a successor, as a temporal destroy leaves a record
    # (the macro has no destroy action, so the period is closed in SQL).
    land!(ids.closed_old, ~U[2019-05-01 00:00:00Z], "Qualification")
    close!(ids.closed_old, ~U[2020-05-01 00:00:00Z])
    land!(ids.closed_recent, ~U[2019-05-01 00:00:00Z], "Qualification")
    close!(ids.closed_recent, ~U[2025-06-01 00:00:00Z])

    ids
  end

  defp expected_after_purge do
    %{
      unchanged: [{~U[2018-01-01 00:00:00.000000Z], nil}],
      changed: [
        {~U[2020-06-01 00:00:00.000000Z], ~U[2025-06-01 00:00:00.000000Z]},
        {~U[2025-06-01 00:00:00.000000Z], nil}
      ],
      at_cutoff: [{~U[2024-01-01 00:00:00.000000Z], @cutoff}, {@cutoff, nil}],
      deleted: [{~U[2020-03-01 00:00:00.000000Z], nil}],
      closed_old: [],
      closed_recent: [{~U[2019-05-01 00:00:00.000000Z], ~U[2025-06-01 00:00:00.000000Z]}]
    }
  end

  defp close!(external_id, at) do
    Repo.query!(
      "UPDATE source_records SET valid_at = tstzrange(lower(valid_at), $2) " <>
        "WHERE external_id = $1 AND upper_inf(valid_at)",
      [external_id, at]
    )
  end

  defp periods_of(ids), do: Map.new(ids, fn {name, id} -> {name, periods(id)} end)

  defp periods(external_id) do
    external_id
    |> Observations.history()
    |> Enum.map(&{&1.valid_at.lower, &1.valid_at.upper})
  end
end
