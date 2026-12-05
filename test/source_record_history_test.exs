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

  alias AshDiscreteBusinessEvents.Fixtures.MemberScopedSourceRecord
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.RegionMembership
  alias AshDiscreteBusinessEvents.Fixtures.RegionScopedSourceRecord
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord
  alias AshDiscreteBusinessEvents.Fixtures.TenantSourceRecord
  alias AshDiscreteBusinessEvents.SourceRecord.HistoryAsOf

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

  test "region narrows to one record; without it each region's versions come back as one timeline",
       %{external_id: id} do
    # The two regions' versions alternate in time.
    Observations.land!(external_id: id, fetched_at: @t1)
    Observations.land!(external_id: id, region: :ca, residency_tag: "ca", fetched_at: @t2)
    Observations.land!(external_id: id, raw_payload: stage("Proposal"), fetched_at: @t3)

    Observations.land!(
      external_id: id,
      region: :ca,
      residency_tag: "ca",
      raw_payload: stage("Proposal"),
      fetched_at: @t4
    )

    assert [%{region: :us, valid_at: %{lower: @t1}}, %{region: :us, valid_at: %{lower: @t3}}] =
             SourceRecord.history!(:salesforce, :opportunity, id, %{region: :us})

    assert [%{region: :ca, valid_at: %{lower: @t2}}, %{region: :ca, valid_at: %{lower: @t4}}] =
             SourceRecord.history!(:salesforce, :opportunity, id, %{region: :ca})

    # Sorted by region first, so the timelines never interleave.
    assert SourceRecord.history!(:salesforce, :opportunity, id)
           |> Enum.map(&{&1.region, &1.valid_at.lower}) ==
             [{:ca, @t2}, {:ca, @t4}, {:us, @t1}, {:us, @t3}]
  end

  test "an explicit as_of is refused, not dropped", %{external_id: id} do
    Observations.land!(external_id: id, fetched_at: @t1)

    for as_of <- [@t2, DateTime.add(DateTime.utc_now(), 1, :day)] do
      assert {:error, %Ash.Error.Invalid{errors: [%HistoryAsOf{as_of: ^as_of}]} = error} =
               SourceRecord.history(:salesforce, :opportunity, id, as_of: as_of)

      assert Exception.message(error) =~ "takes no `as_of`"

      assert {:error, %Ash.Error.Invalid{errors: [%HistoryAsOf{}]}} =
               SourceRecord
               |> Ash.Query.as_of(as_of)
               |> Ash.Query.for_read(:history, %{
                 source: :salesforce,
                 stream: :opportunity,
                 external_id: id
               })
               |> Ash.read()
    end

    # `:now` is what an unset `as_of` means.
    assert [_] = SourceRecord.history!(:salesforce, :opportunity, id, as_of: :now)
  end

  test "keyset pagination walks the same order", %{external_id: id} do
    Observations.land!(external_id: id, fetched_at: @t1)
    Observations.land!(external_id: id, region: :ca, residency_tag: "ca", fetched_at: @t2)
    Observations.land!(external_id: id, raw_payload: stage("Proposal"), fetched_at: @t3)

    Observations.land!(
      external_id: id,
      region: :ca,
      residency_tag: "ca",
      raw_payload: stage("Proposal"),
      fetched_at: @t4
    )

    expected = [{:ca, @t2}, {:ca, @t4}, {:us, @t1}, {:us, @t3}]

    page = SourceRecord.history!(:salesforce, :opportunity, id, page: [limit: 3])
    assert %Ash.Page.Keyset{more?: true} = page

    next = Ash.page!(page, :next)
    assert %Ash.Page.Keyset{more?: false} = next

    assert Enum.map(page.results ++ next.results, &{&1.region, &1.valid_at.lower}) == expected

    # without `page:` it is a plain list
    assert is_list(SourceRecord.history!(:salesforce, :opportunity, id))
  end

  test "it is scoped to the tenant", %{external_id: id} do
    Observations.land!(external_id: id, fetched_at: @t1)
    Observations.land!(external_id: id, raw_payload: stage("Proposal"), fetched_at: @t2)
    Observations.land!(external_id: id, region: :ca, residency_tag: "ca", fetched_at: @t3)

    assert [%{residency_tag: "us"}, %{residency_tag: "us"}] =
             TenantSourceRecord.history!(:salesforce, :opportunity, id, tenant: "us")

    assert [%{residency_tag: "ca"}] =
             TenantSourceRecord.history!(:salesforce, :opportunity, id, tenant: "ca")

    assert TenantSourceRecord.history!(:salesforce, :opportunity, id, tenant: "eu") == []

    assert {:error, %Ash.Error.Invalid{}} =
             TenantSourceRecord.history(:salesforce, :opportunity, id)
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

  describe "a policy reached through a temporal relationship" do
    # A record's versions sit between a membership's grant and its revocation.
    @granted ~U[2026-09-01 00:00:00.000000Z]
    @revoked ~U[2026-11-01 00:00:00.000000Z]

    setup %{external_id: id} do
      Observations.land!(external_id: id, fetched_at: @t1)
      Observations.land!(external_id: id, raw_payload: stage("Proposal"), fetched_at: @t2)

      member = %{id: Ash.UUID.generate()}
      former = %{id: Ash.UUID.generate()}

      grant!(member, @granted)
      former |> grant!(@granted) |> Ash.destroy!(as_of: @revoked)

      %{member: member, former: former}
    end

    defp grant!(user, as_of) do
      RegionMembership
      |> Ash.Changeset.for_create(:create, %{region: :us, user_id: user.id}, as_of: as_of)
      |> Ash.create!()
    end

    test "a membership revoked in the past does not grant the history read", %{
      external_id: id,
      member: member,
      former: former
    } do
      assert [%{valid_at: %{lower: @t1}}, %{valid_at: %{lower: @t2}}] =
               MemberScopedSourceRecord.history!(:salesforce, :opportunity, id, actor: member)

      # The revoked membership's version overlapped every record version;
      # it is not valid now, so it grants nothing.
      assert MemberScopedSourceRecord.history!(:salesforce, :opportunity, id, actor: former) == []

      # the current-version read agrees
      assert MemberScopedSourceRecord.by_identity!(:salesforce, :opportunity, id, :us,
               actor: former
             ) == nil
    end

    test "a temporal relationship loaded on the results resolves at now", %{
      external_id: id,
      member: member
    } do
      member_id = member.id

      versions =
        MemberScopedSourceRecord.history!(:salesforce, :opportunity, id,
          actor: member,
          load: :memberships
        )

      assert [_, _] = versions
      assert Enum.all?(versions, &match?([%{user_id: ^member_id}], &1.memberships))

      # loaded afterwards, too
      reloaded =
        versions
        |> Enum.map(&%{&1 | memberships: %Ash.NotLoaded{}})
        |> Ash.load!(:memberships, authorize?: false)

      assert Enum.all?(reloaded, &match?([%{user_id: ^member_id}], &1.memberships))
    end
  end
end
