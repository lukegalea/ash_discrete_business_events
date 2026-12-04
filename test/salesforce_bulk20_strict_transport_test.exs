# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20StrictTransportTest do
  @moduledoc """
  `Adapters.SalesforceBulk20.StrictTransport`, the public fixture
  transport, driven through the adapter: `WHERE` comparisons it
  evaluates itself, `query` versus `queryAll`, field projection, the
  keyset cursor, `LIMIT`, result paging and job polling — and the
  queries it refuses.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport
  alias AshDiscreteBusinessEvents.Dsl.Source

  @source %Source{name: :salesforce, region: :us, rate_budget: []}

  defp stream(overrides) do
    struct(
      %Source.Stream{
        name: :account,
        select: "SELECT Id, Name, SystemModstamp FROM Account",
        lookback_seconds: 0
      },
      overrides
    )
  end

  defp fetch(stream, cursor \\ nil, opts \\ []) do
    SalesforceBulk20.fetch_batch(
      @source,
      stream,
      %{},
      cursor,
      Keyword.merge([transport: StrictTransport, sleep: fn _ -> :ok end], opts)
    )
  end

  defp row(id, minute, extra \\ %{}) do
    Map.merge(
      %{
        "Id" => id,
        "Name" => "Account #{id}",
        "StageName" => "Prospecting",
        "IsDeleted" => "false",
        "Amount" => "100",
        "SystemModstamp" =>
          ~U[2026-03-01 09:00:00.000Z] |> DateTime.add(minute, :minute) |> DateTime.to_iso8601()
      },
      extra
    )
  end

  defp ids(batch), do: Enum.map(batch.records, & &1["Id"])

  describe "WHERE" do
    setup do
      StrictTransport.stage([
        row("001A", 0, %{"StageName" => "Closed Won"}),
        row("001B", 1, %{"StageName" => "Closed Lost", "Amount" => ""}),
        row("001C", 2, %{"StageName" => "O'Brien \\ Co"}),
        row("001D", 3)
      ])
    end

    test "equality, inequality, OR and AND are evaluated" do
      for {where, expected} <- [
            {"StageName = 'Closed Won'", ["001A"]},
            {"StageName != 'Closed Won'", ["001B", "001C", "001D"]},
            {"StageName = 'Closed Won' OR StageName = 'Closed Lost'", ["001A", "001B"]},
            {"StageName != 'Closed Won' AND Amount = 100", ["001C", "001D"]},
            {"Amount = null", ["001B"]},
            {"IsDeleted = false", ["001A", "001B", "001C", "001D"]},
            {~S"StageName = 'O\'Brien \\ Co'", ["001C"]}
          ] do
        assert {:ok, batch} = fetch(stream(where: where))
        assert ids(batch) == expected, "where #{where}"
      end
    end

    test "combines with the cursor condition" do
      assert {:ok, batch} =
               fetch(stream(where: "StageName != 'Closed Won'"), %{
                 "SystemModstamp" => "2026-03-01T09:01:00.000Z"
               })

      assert ids(batch) == ["001C", "001D"]
    end

    test "a condition it cannot read is refused, never ignored" do
      for where <- [
            "StageName LIKE 'Closed%'",
            "StageName = 'A' OR StageName = 'B' AND Amount = 1",
            "CloseDate > 2026-01-01"
          ] do
        assert {:error, {:malformed_query, message}} = fetch(stream(where: where))
        assert message =~ "condition"
      end
    end

    test "a registered predicate answers its exact condition" do
      StrictTransport.stage([row("001A", 0), row("001B", 1)],
        conditions: %{
          "Name LIKE 'Account 001B%'" => &String.starts_with?(&1["Name"], "Account 001B")
        }
      )

      assert {:ok, batch} = fetch(stream(where: "Name LIKE 'Account 001B%'"))
      assert ids(batch) == ["001B"]
    end
  end

  describe "query and queryAll" do
    setup do
      StrictTransport.stage([
        row("00TA", 0),
        row("00TB", 1, %{"IsDeleted" => "true"}),
        row("00TC", 2, %{"IsArchived" => "true"})
      ])
    end

    test "a plain query hides deleted and archived rows" do
      assert {:ok, batch} =
               fetch(stream(select: "SELECT Id, IsDeleted, SystemModstamp FROM Task"))

      assert ids(batch) == ["00TA"]
    end

    test "queryAll returns them" do
      assert {:ok, batch} =
               fetch(
                 stream(select: "SELECT Id, IsDeleted, SystemModstamp FROM Task", query_all: true)
               )

      assert ids(batch) == ["00TA", "00TB", "00TC"]
      assert Enum.at(batch.records, 1)["IsDeleted"] == "true"
    end
  end

  test "a merged row (deleted, with MasterRecordId) is hidden from query and served by queryAll" do
    StrictTransport.stage([
      row("001A", 0, %{"MasterRecordId" => ""}),
      row("001B", 1, %{"IsDeleted" => "true", "MasterRecordId" => "001A"})
    ])

    select = "SELECT Id, IsDeleted, MasterRecordId, SystemModstamp FROM Account"

    assert {:ok, plain} = fetch(stream(select: select))
    assert ids(plain) == ["001A"]

    assert {:ok, all} = fetch(stream(select: select, query_all: true))

    assert Enum.map(all.records, &{&1["Id"], &1["IsDeleted"], &1["MasterRecordId"]}) ==
             [{"001A", "false", ""}, {"001B", "true", "001A"}]
  end

  test "rows come back projected onto the selected fields, in SystemModstamp, Id order" do
    StrictTransport.stage([row("001B", 5), row("001A", 5), row("001C", 1, %{"Name" => nil})])

    assert {:ok, batch} = fetch(stream(select: "SELECT Id, Name, SystemModstamp FROM Account"))

    assert batch.records == [
             %{"Id" => "001C", "Name" => "", "SystemModstamp" => "2026-03-01T09:01:00.000Z"},
             %{
               "Id" => "001A",
               "Name" => "Account 001A",
               "SystemModstamp" => "2026-03-01T09:05:00.000Z"
             },
             %{
               "Id" => "001B",
               "Name" => "Account 001B",
               "SystemModstamp" => "2026-03-01T09:05:00.000Z"
             }
           ]
  end

  test "the keyset cursor resumes inside a tie; LIMIT cuts" do
    StrictTransport.stage(for id <- ~w(001A 001B 001C 001D), do: row(id, 7))

    assert {:ok, first} = fetch(stream([]), nil, limit: 3)
    assert ids(first) == ["001A", "001B", "001C"]
    refute first.complete?

    assert {:ok, second} = fetch(stream([]), first.next_cursor, limit: 3)
    assert ids(second) == ["001D"]
    assert second.complete?
  end

  test "results are paged; more than one page is a chunked job" do
    StrictTransport.stage(for(n <- 1..5, do: row("001#{n}", n)), page_size: 2)

    assert {:ok, batch} = fetch(stream([]))
    assert ids(batch) == ["0011", "0012", "0013", "0014", "0015"]
    assert batch.pk_chunked?
    assert_received {:strict_bulk20, _soql, ["0011", "0012", "0013", "0014", "0015"]}

    StrictTransport.stage([row("0011", 1)], page_size: 2)
    assert {:ok, %{pk_chunked?: false}} = fetch(stream([]))
  end

  test "a job may stay in progress for some polls, or forever" do
    StrictTransport.stage([row("001A", 0)], polls_before_complete: 2)
    assert {:ok, batch} = fetch(stream([]))
    assert ids(batch) == ["001A"]
    # 1 create + 3 polls + 1 download.
    assert batch.api_calls_used == 5

    StrictTransport.stage([row("001A", 0)], polls_before_complete: :never)
    assert {:error, :job_timeout} = fetch(stream([]), nil, max_polls: 3)
  end

  test "a query of any other shape is refused" do
    StrictTransport.stage([])

    assert {:error, {:malformed_query, _}} =
             StrictTransport.create_query_job(nil, "SELECT Id FROM Account", [])

    assert {:error, {:malformed_query, message}} =
             StrictTransport.create_query_job(
               nil,
               "SELECT Id FROM Account WHERE (SystemModstamp > '2026-03-01T09:10:00.000Z') " <>
                 "ORDER BY SystemModstamp, Id",
               []
             )

    assert message =~ "should not be enclosed in quotes"
  end
end
