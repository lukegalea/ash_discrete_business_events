# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.MappingBackfillTest do
  @moduledoc """
  The re-mapping backfill executor (`Mappings.Backfill`).

  Refusals first (authority, missing and unknown context, rows that do not
  map), then the contract: a dry-run writes nothing and reports the diff the
  real run applies; the run id is content-derived; changed facts become
  superseding events and the originals stay untouched; lineage names the
  mapping version as an input; and the replay-equivalence gate holds over a
  backfilled ledger.
  """

  use ExUnit.Case, async: false

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.FixtureCorpus

  alias AshDiscreteBusinessEvents.Fixtures.{
    CorpusHost,
    CorpusProjector,
    GuardedSourceRecord,
    Ledger,
    MappingVersion,
    Observations,
    PipelineHistory,
    RemapHost
  }

  alias AshDiscreteBusinessEvents.{Lineage, Mappings, Retention}
  alias AshDiscreteBusinessEvents.Mappings.Backfill
  alias AshDiscreteBusinessEvents.Test.Repo
  alias AshOpenLineage.Transport.InMemory

  @moduletag :db

  @mapping :opportunity_stage_changed
  @window %{from: ~U[2031-01-01 00:00:00Z], to: ~U[2031-02-01 00:00:00Z]}
  @attrs %{subject_type: "crm.opportunity", actor_type: "crm.system"}

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo)

    Repo.delete_all(PipelineHistory)
    Repo.delete_all("bizev_projection_checkpoints")
    Repo.delete_all(MappingVersion)

    start_supervised!(InMemory)
    InMemory.clear()

    :ok
  end

  # ── refusals ──────────────────────────────────────────────────────────

  describe "authority" do
    test "a viewer without the SourceRecord read grant is refused before anything is read or emitted" do
      v1 = activate(CorpusHost)

      assert {:error, :forbidden} =
               Backfill.run(opts(v1, source_record: GuardedSourceRecord, actor: %{role: :viewer}))

      assert {:error, :forbidden} =
               Backfill.run(
                 opts(v1, source_record: GuardedSourceRecord, actor: nil, dry_run?: false)
               )

      assert InMemory.events() == []
    end

    test "the read grant is honoured when held" do
      v1 = activate(CorpusHost)

      assert {:ok, %{dry_run?: true}} =
               Backfill.run(opts(v1, source_record: GuardedSourceRecord, actor: %{role: :reader}))
    end

    test "the ledger's own policy still governs every write: a refused append writes nothing" do
      land!("0065fAUTH1", ~U[2031-01-05 10:00:00Z], "Qualification", "10")
      v1 = activate(CorpusHost)
      before = ledger_count()

      assert {:error, _} =
               Backfill.run(opts(v1, dry_run?: false, actor: %{blocked?: true}))

      assert ledger_count() == before
      assert [%{"eventType" => "START"}, %{"eventType" => "FAIL"}] = InMemory.events()
    end
  end

  describe "missing and unknown context" do
    test "no mapping version" do
      assert {:error, :mapping_version_required} = Backfill.run(opts(nil))
      assert {:error, :mapping_version_required} = Backfill.run(opts(%{status: :active}))
    end

    test "a real run needs an ACTIVE version; a dry-run may what-if a draft" do
      draft = publish(RemapHost)
      assert draft.status == :draft

      assert {:error, {:mapping_version_not_active, :draft}} =
               Backfill.run(opts(draft, dry_run?: false))

      assert {:ok, %{dry_run?: true}} = Backfill.run(opts(draft))
      assert InMemory.events() == []
    end

    test "a version for a source the host does not declare" do
      v1 = activate(CorpusHost)

      assert {:error, {:unknown_source, :hubspot}} =
               Backfill.run(opts(%{v1 | source_name: :hubspot}))

      assert {:error, :host_required} = Backfill.run(opts(v1, host: nil))
    end

    test "a range without an exclusive upper bound is refused" do
      v1 = activate(CorpusHost)

      assert {:error, :range_required} = Backfill.run(opts(v1, range: %{from: nil}))
      assert {:error, :range_required} = Backfill.run(opts(v1, range: nil))
    end

    test "a range that reaches back before the latest purge cutoff is refused" do
      land!("0065fPURGE1", ~U[2025-01-05 10:00:00Z], "Qualification", "10")
      land!("0065fPURGE1", ~U[2025-06-05 10:00:00Z], "Proposal", "20")
      cutoff = ~U[2026-01-01 00:00:00.000000Z]

      assert {:ok, %{deleted: 1}} =
               Retention.purge_ended_before(
                 AshDiscreteBusinessEvents.Fixtures.SourceRecord,
                 cutoff,
                 ledger: Ledger,
                 region: :us
               )

      v1 = activate(CorpusHost)

      for from <- [nil, ~U[2025-01-01 00:00:00Z], DateTime.add(cutoff, -1, :microsecond)],
          dry_run? <- [true, false] do
        assert {:error, {:range_purged, %{from: ^from, purged_before: ^cutoff}}} =
                 Backfill.run(opts(v1, range: %{from: from, to: @window.to}, dry_run?: dry_run?))
      end

      assert InMemory.events() == []

      # From the cutoff on, every version that landed is still there.
      assert {:ok, %{dry_run?: true}} =
               Backfill.run(opts(v1, range: %{from: cutoff, to: @window.to}))
    end

    test "a row that does not map stops a real run before it writes, and the dry-run names it" do
      land!("0065fGOOD1", ~U[2031-01-05 10:00:00Z], "Qualification", "10")

      Observations.land!(
        external_id: "0065fBAD01",
        fetched_at: ~U[2031-01-06 10:00:00Z],
        raw_payload: %{"StageName" => "Qualification"}
      )

      v1 = activate(CorpusHost)
      before = ledger_count()

      assert {:ok, report} = Backfill.run(opts(v1))
      assert report.counts.errors == 1
      assert [%{subject: "0065fBAD01"}] = report.errors
      assert report.counts.new == 1

      assert {:error, {:unmappable, %{errors: [%{subject: "0065fBAD01"}]}}} =
               Backfill.run(opts(v1, dry_run?: false))

      assert ledger_count() == before
      assert InMemory.events() == []
    end
  end

  # ── the contract ──────────────────────────────────────────────────────

  describe "a backfill over landed history" do
    setup do
      # Two subjects: A moves twice and carries a cursor-only re-observation
      # (same payload, new version); B is landed once.
      land!(
        "0065fSUBJA1",
        ~U[2031-01-05 10:00:00Z],
        "Qualification",
        "10",
        "2031-01-05T09:00:00.000+0000"
      )

      land!(
        "0065fSUBJA1",
        ~U[2031-01-06 10:00:00Z],
        "Proposal",
        "20",
        "2031-01-06T09:00:00.000+0000"
      )

      land!(
        "0065fSUBJB1",
        ~U[2031-01-07 10:00:00Z],
        "Closed Won",
        "30",
        "2031-01-07T09:00:00.000+0000"
      )

      v1 = activate(CorpusHost)
      {:ok, first} = Backfill.run(opts(v1, dry_run?: false))

      %{v1: v1, first: first}
    end

    test "the first backfill records every truth point as a new event", %{first: first} do
      assert first.counts.new == 3
      assert first.counts.corrections == 0
      assert first.dry_run? == false

      assert Enum.sort(Enum.map(events("0065fSUBJA1"), & &1.data["stage"])) ==
               ["Proposal", "Qualification"]
    end

    test "a second run of the same backfill is the same run and writes nothing", %{
      v1: v1,
      first: first
    } do
      before = ledger_count()

      {:ok, again} = Backfill.run(opts(v1, dry_run?: false))

      assert again.run_id == first.run_id
      assert again.counts.new == 0
      assert again.counts.corrections == 0
      assert again.counts.unchanged == 3
      assert ledger_count() == before
    end

    test "the run id is content-derived from purpose, range and mapping version", %{
      v1: v1,
      first: first
    } do
      v2 = activate(RemapHost)
      {:ok, other_version} = Backfill.run(opts(v2))

      {:ok, other_range} =
        Backfill.run(opts(v1, range: %{@window | to: ~U[2031-03-01 00:00:00Z]}))

      assert first.run_id == run_id(v1, @window)
      assert other_version.run_id == run_id(v2, @window)
      refute other_version.run_id == first.run_id
      refute other_range.run_id == first.run_id
    end

    test "a dry-run writes nothing and reports the diff the real run then applies", %{v1: v1} do
      v2 = activate(RemapHost)
      before = ledger_count()
      InMemory.clear()

      {:ok, dry} = Backfill.run(opts(v2))

      assert dry.dry_run?
      assert ledger_count() == before
      assert InMemory.events() == []
      assert dry.counts.corrections == 3
      assert dry.counts.new == 0

      for change <- dry.changes do
        assert change.kind == :correction
        assert Map.has_key?(change.before, "amount")
        refute Map.has_key?(change.after, "amount")
      end

      {:ok, real} = Backfill.run(opts(v2, dry_run?: false))

      assert real.changes == dry.changes
      assert real.counts == dry.counts
      assert ledger_count() == before + 3

      # …and the diff is spent: the next dry-run finds nothing to do.
      {:ok, spent} = Backfill.run(opts(v2))
      assert spent.changes == []
      assert spent.counts.unchanged == 3

      _ = v1
    end

    test "corrections supersede the originals, which are never rewritten", %{v1: v1} do
      originals = Map.new(events("0065fSUBJA1") ++ events("0065fSUBJB1"), &{&1.id, &1})
      v2 = activate(RemapHost)

      {:ok, _} = Backfill.run(opts(v2, dry_run?: false))

      all = events("0065fSUBJA1") ++ events("0065fSUBJB1")
      corrections = Enum.filter(all, & &1.supersedes_event_id)

      assert length(corrections) == 3
      assert Enum.all?(corrections, &Map.has_key?(originals, &1.supersedes_event_id))

      for {id, original} <- originals do
        untouched = Ledger.by_id!(id, :us)
        assert untouched.hash == original.hash
        assert untouched.data == original.data
        assert untouched.supersedes_event_id == nil
      end

      assert Enum.all?(corrections, &(&1.provenance["mapping_version_hash"] == v2.version_hash))
      assert Enum.all?(corrections, &(&1.provenance["remap_run_id"] == run_id(v2, @window)))
      refute Enum.any?(corrections, &Map.has_key?(&1.data, "amount"))
      _ = v1
    end

    test "lineage names the mapping version as an input and counts the events written" do
      InMemory.clear()
      v2 = activate(RemapHost)
      {:ok, real} = Backfill.run(opts(v2, dry_run?: false))

      assert [%{"eventType" => "START"} = start, %{"eventType" => "COMPLETE"} = complete] =
               InMemory.events()

      rules = Lineage.rules_dataset(@mapping, v2.version_hash)

      for event <- [start, complete] do
        assert event["run"]["runId"] == real.run_id
        assert event["job"]["name"] == "bizev.remap.opportunity_stage_changed"

        assert %{"namespace" => "bizev", "name" => ^rules} =
                 Enum.find(event["inputs"], &(&1["name"] == rules))

        assert Enum.any?(event["inputs"], &(&1["name"] == "bizev.raw.salesforce.opportunity"))
        assert [%{"name" => "bizev.ledger.us"}] = event["outputs"]
      end

      assert [%{"facets" => %{"bizevStats" => %{"rowCount" => 3}}}] = complete["outputs"]
    end

    test "a range bounds what is re-mapped", %{v1: _v1} do
      v2 = activate(RemapHost)
      early = %{from: ~U[2031-01-01 00:00:00Z], to: ~U[2031-01-06 12:00:00Z]}

      {:ok, report} = Backfill.run(opts(v2, range: early))

      assert report.counts.rows == 2
      assert report.counts.corrections == 2
    end
  end

  # ── the replay-equivalence gate ───────────────────────────────────────

  describe "replay equivalence" do
    @subject "0065f000000000004"

    setup do
      start_supervised!(FixtureCorpus.Auth)
      FixtureCorpus.Auth.reset()
      start_supervised!(FixtureCorpus.Revisions)
      FixtureCorpus.Revisions.clear()
      :ok
    end

    test "the projection of a backfilled ledger rebuilds to byte-identical periods" do
      {:ok, first} = corpus_import()
      assert CorpusProjector.drain(:us) == first.ledger_events

      before_value = pipeline_value(@subject)
      assert before_value.amount != nil

      v2 = activate(RemapHost)
      range = %{from: nil, to: ~U[2099-01-01 00:00:00Z]}

      {:ok, dry} = Backfill.run(opts(v2, range: range))
      assert dry.counts.errors == 0
      assert dry.counts.corrections > 0

      {:ok, real} = Backfill.run(opts(v2, range: range, dry_run?: false))
      assert real.counts == dry.counts

      written = real.counts.new + real.counts.corrections
      assert CorpusProjector.drain(:us) == written

      live = snapshot()
      restated = pipeline_value(@subject)
      assert restated.stage == before_value.stage
      assert restated.amount == nil

      Repo.delete_all(PipelineHistory)
      Repo.delete_all("bizev_projection_checkpoints")

      assert CorpusProjector.drain(:us) == first.ledger_events + written
      assert snapshot() == live

      # A fixed point: with the ledger caught up, the backfill has nothing to add.
      {:ok, spent} = Backfill.run(opts(v2, range: range))
      assert spent.changes == []
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────

  defp opts(version, overrides \\ []) do
    Keyword.merge(
      [
        host: RemapHost,
        source_record: AshDiscreteBusinessEvents.Fixtures.SourceRecord,
        ledger: Ledger,
        mapping_version: version,
        range: @window,
        event_attrs: @attrs,
        authorize?: true
      ],
      overrides
    )
  end

  defp publish(host) do
    {:ok, version} = Mappings.publish(host, @mapping, MappingVersion)
    version
  end

  defp activate(host) do
    version = publish(host)

    if version.status == :active do
      version
    else
      {:ok, validated} = MappingVersion.validate_version(version)
      Mappings.activate!(validated)
    end
  end

  defp run_id(version, range) do
    Lineage.run_id(%{
      purpose: :remap_backfill,
      ledger_range: %{
        "source" => "salesforce",
        "stream" => "opportunity",
        "region" => "us",
        "from" => range.from && DateTime.to_iso8601(range.from),
        "to" => DateTime.to_iso8601(range.to)
      },
      mapping_versions: [Lineage.rules_dataset(version.mapping_name, version.version_hash)]
    })
  end

  defp land!(external_id, fetched_at, stage, amount, modstamp \\ "2031-01-04T09:00:00.000+0000") do
    Observations.land!(
      external_id: external_id,
      fetched_at: fetched_at,
      raw_payload: %{
        "Id" => external_id,
        "StageName" => stage,
        "Amount" => amount,
        "SystemModstamp" => modstamp
      }
    )
  end

  defp events(subject), do: Ledger.by_subject!(:us, subject)

  defp ledger_count, do: length(Ledger.by_region!(:us))

  defp corpus_import do
    FixtureCorpus.import(
      host: CorpusHost,
      source: :salesforce,
      stream: :opportunity,
      source_record: AshDiscreteBusinessEvents.Fixtures.SourceRecord,
      ledger: Ledger,
      mapping_name: @mapping,
      mapping_version_resource: MappingVersion
    )
  end

  defp pipeline_value(subject) do
    require Ash.Query

    PipelineHistory
    |> Ash.Query.filter(subject == ^subject and region == :us)
    |> Ash.read_one!(authorize?: false)
  end

  defp snapshot do
    import Ecto.Query

    Repo.all(
      from(p in PipelineHistory,
        order_by: [asc: p.subject, asc: fragment("lower(?)", p.valid_at)]
      )
    )
    |> Enum.map(fn p ->
      %{
        region: p.region,
        subject: p.subject,
        stage: p.stage,
        amount: p.amount,
        corrections: p.corrections,
        valid_at: %{lower: p.valid_at.lower, upper: p.valid_at.upper}
      }
    end)
  end
end
