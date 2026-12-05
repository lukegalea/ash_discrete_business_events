# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SyncRunReferenceTest do
  @moduledoc """
  A sync run's reference rides every version it lands
  (`source_metadata["sync_run"]`), so a downstream step selects "the
  versions this run landed" with `Sync.landed_versions/2`. An identical
  re-observation lands nothing, so it keeps the reference of the run that
  landed it.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport
  alias AshDiscreteBusinessEvents.Adapters.Sync
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord
  alias AshDiscreteBusinessEvents.Info

  @moduletag :db

  defmodule Host.Runs do
    @moduledoc false
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :salesforce do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)

        stream :run_account do
          select "SELECT Id, Name, SystemModstamp FROM Account"
        end
      end
    end
  end

  defmodule Auth do
    @moduledoc false
    def resolve(_source), do: {:ok, %{instance_url: "https://example.invalid", token: "t"}}
  end

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)
    :ok
  end

  defp sync(fetched_at, opts) do
    source = Info.source(Host.Runs, :salesforce)

    Sync.run(
      Keyword.merge(
        [
          source: source,
          stream: Info.stream_of(source, :run_account),
          source_record: SourceRecord,
          cursor: nil,
          fetched_at: fetched_at,
          transport: StrictTransport,
          auth_provider: Auth
        ],
        opts
      )
    )
  end

  defp id_prefix do
    "001" <> String.pad_leading(Integer.to_string(System.unique_integer([:positive])), 9, "0")
  end

  defp row(prefix, n, name) do
    %{
      "Id" => prefix <> String.pad_leading(Integer.to_string(n), 3, "0"),
      "Name" => name,
      "SystemModstamp" => "2026-03-01T09:0#{n}:00.000Z"
    }
  end

  test "every landed version carries the run reference; the selection returns exactly them" do
    prefix = id_prefix()
    run_a = "run-" <> Ecto.UUID.generate()
    run_b = "run-" <> Ecto.UUID.generate()

    StrictTransport.stage(%{"Account" => [row(prefix, 0, "A"), row(prefix, 1, "B")]})
    assert {:ok, first} = sync(~U[2026-03-01 10:00:00Z], sync_run: run_a)
    assert first.landed == 2
    assert first.sync_run == run_a

    for n <- ["000", "001"] do
      assert [version] = Observations.history(prefix <> n, :run_account)
      assert version.source_metadata["sync_run"] == run_a
      assert version.source_metadata["adapter"] =~ "SalesforceBulk20"
    end

    # Run B: row 0 unchanged (a no-op), row 1 changed, row 2 new.
    StrictTransport.stage(%{
      "Account" => [row(prefix, 0, "A"), row(prefix, 1, "B2"), row(prefix, 2, "C")]
    })

    assert {:ok, second} = sync(~U[2026-03-01 11:00:00Z], sync_run: run_b)
    assert second.landed == 2

    landed_b = Sync.landed_versions(SourceRecord, run_b)

    assert landed_b |> Enum.map(& &1.external_id) |> Enum.sort() == [
             prefix <> "001",
             prefix <> "002"
           ]

    assert Enum.all?(landed_b, &(&1.source_metadata["sync_run"] == run_b))

    # Run A's versions stay selectable after run B superseded one of them.
    landed_a = Sync.landed_versions(SourceRecord, run_a)

    assert landed_a |> Enum.map(& &1.external_id) |> Enum.sort() == [
             prefix <> "000",
             prefix <> "001"
           ]

    assert Enum.find(landed_a, &(&1.external_id == prefix <> "001")).raw_payload["Name"] == "B"
  end

  test "an integer reference works the same way" do
    prefix = id_prefix()
    run = System.unique_integer([:positive])
    StrictTransport.stage(%{"Account" => [row(prefix, 0, "A")]})

    assert {:ok, %{landed: 1, sync_run: ^run}} = sync(~U[2026-03-01 10:00:00Z], sync_run: run)
    assert [version] = Sync.landed_versions(SourceRecord, run)
    assert version.external_id == prefix <> "000"
  end

  test "without a reference nothing is stamped (the metadata is unchanged)" do
    prefix = id_prefix()
    StrictTransport.stage(%{"Account" => [row(prefix, 0, "A")]})

    assert {:ok, %{sync_run: nil}} = sync(~U[2026-03-01 10:00:00Z], [])
    assert [version] = Observations.history(prefix <> "000", :run_account)
    assert Map.keys(version.source_metadata) == ["adapter"]
  end

  test "a reference that is not a string or an integer is refused before anything lands" do
    StrictTransport.stage(%{"Account" => [row(id_prefix(), 0, "A")]})

    assert {:error, %ArgumentError{message: message}} =
             sync(~U[2026-03-01 10:00:00Z], sync_run: %{id: 1})

    assert message =~ ":sync_run"
  end
end
