# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SourceRecordHistoryTest do
  @moduledoc """
  The `:history` read: every landed version of a record by source, stream
  and external id, in landing order, narrowed by the host's policies like
  every other read.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.RegionScopedSourceRecord
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord

  @moduletag :db

  @t1 ~U[2026-10-01 14:09:41.000000Z]
  @t2 ~U[2026-10-02 09:00:00.000000Z]
  @t3 ~U[2026-10-03 09:00:00.000000Z]
  @t4 ~U[2026-10-04 09:00:00.000000Z]

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)
    %{external_id: Observations.external_id()}
  end

  defp stage(name), do: %{"Id" => "0065f000003Xy7ZAAS", "StageName" => name}

  test "returns every landed version, oldest first, the current one last", %{external_id: id} do
    Observations.land!(external_id: id, raw_payload: stage("Qualification"), fetched_at: @t1)
    Observations.land!(external_id: id, raw_payload: stage("Proposal"), fetched_at: @t2)
    # an identical re-observation lands nothing
    Observations.land!(external_id: id, raw_payload: stage("Proposal"), fetched_at: @t3)
    Observations.land!(external_id: id, raw_payload: stage("Closed Won"), fetched_at: @t4)

    # the same external id in another stream is another record
    Observations.land!(
      external_id: id,
      stream: :account,
      raw_payload: stage("x"),
      fetched_at: @t2
    )

    versions = SourceRecord.history!(:salesforce, :opportunity, id)

    assert Enum.map(versions, & &1.raw_payload["StageName"]) ==
             ["Qualification", "Proposal", "Closed Won"]

    assert Enum.map(versions, &{&1.valid_at.lower, &1.valid_at.upper}) ==
             [{@t1, @t2}, {@t2, @t4}, {@t4, nil}]

    assert Enum.all?(versions, &(&1.stream == :opportunity and &1.external_id == id))

    # the same rows, in the same order, as the table holds them
    assert Enum.map(versions, & &1.valid_at) ==
             Enum.map(Observations.history(id), & &1.valid_at)

    # a plain read still answers one version: the current one
    assert [%{raw_payload: %{"StageName" => "Closed Won"}}] =
             SourceRecord
             |> Ash.Query.for_read(:read)
             |> Ash.Query.do_filter(external_id: id, stream: :opportunity)
             |> Ash.read!()
  end

  test "an unknown record has no history", %{external_id: id} do
    assert SourceRecord.history!(:salesforce, :opportunity, id) == []
  end

  test "region narrows to one record; without it every region's versions come back", %{
    external_id: id
  } do
    Observations.land!(external_id: id, fetched_at: @t1)
    Observations.land!(external_id: id, region: :ca, residency_tag: "ca", fetched_at: @t2)

    Observations.land!(
      external_id: id,
      region: :ca,
      residency_tag: "ca",
      raw_payload: stage("Proposal"),
      fetched_at: @t3
    )

    assert [%{region: :us}] = SourceRecord.history!(:salesforce, :opportunity, id, %{region: :us})

    assert [%{region: :ca, valid_at: %{lower: @t2}}, %{region: :ca, valid_at: %{lower: @t3}}] =
             SourceRecord.history!(:salesforce, :opportunity, id, %{region: :ca})

    regions = SourceRecord.history!(:salesforce, :opportunity, id) |> Enum.map(& &1.region)
    assert Enum.sort(regions) == [:ca, :ca, :us]
  end

  test "the host's policies narrow it as they narrow every read", %{external_id: id} do
    Observations.land!(external_id: id, fetched_at: @t1)
    Observations.land!(external_id: id, raw_payload: stage("Proposal"), fetched_at: @t2)
    Observations.land!(external_id: id, region: :ca, residency_tag: "ca", fetched_at: @t3)

    us = %{region: :us}

    assert [%{region: :us}, %{region: :us}] =
             RegionScopedSourceRecord.history!(:salesforce, :opportunity, id, actor: us)

    assert [%{region: :ca}] =
             RegionScopedSourceRecord.history!(:salesforce, :opportunity, id,
               actor: %{region: :ca}
             )

    # the current-version reads agree on what the actor may see
    assert %{region: :us} =
             RegionScopedSourceRecord.by_identity!(:salesforce, :opportunity, id, :us, actor: us)

    assert RegionScopedSourceRecord.by_identity!(:salesforce, :opportunity, id, :ca, actor: us) ==
             nil

    assert RegionScopedSourceRecord.history!(:salesforce, :opportunity, id, %{region: :ca},
             actor: us
           ) == []
  end
end
