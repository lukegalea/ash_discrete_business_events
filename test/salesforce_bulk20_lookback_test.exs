# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20LookbackTest do
  @moduledoc """
  The cursor reaches back: a row committed after a query's snapshot with
  a `SystemModstamp` at or below the batch's largest stamp is fetched by
  the next run. A batch that caught up resumes from
  `max(SystemModstamp) − lookback` (the stream's `lookback_seconds`,
  default 300); landing is idempotent, so the overlap writes nothing.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport
  alias AshDiscreteBusinessEvents.Adapters.Sync
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord
  alias AshDiscreteBusinessEvents.Info

  @moduletag :db

  defmodule Host.Lookback do
    @moduledoc false
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :salesforce do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)

        stream :lookback_account do
          select "SELECT Id, Name, SystemModstamp FROM Account"
        end

        stream :lookback_wide do
          select "SELECT Id, Name, SystemModstamp FROM Account"
          lookback_seconds(3_600)
        end

        stream :lookback_none do
          select "SELECT Id, Name, SystemModstamp FROM Account"
          lookback_seconds(0)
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

  defp sync(stream_name, cursor, fetched_at, opts \\ []) do
    source = Info.source(Host.Lookback, :salesforce)

    Sync.run(
      Keyword.merge(
        [
          source: source,
          stream: Info.stream_of(source, stream_name),
          source_record: SourceRecord,
          cursor: cursor,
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

  defp stamp(minute) do
    ~U[2026-03-01 09:00:00.000Z] |> DateTime.add(minute, :minute) |> DateTime.to_iso8601()
  end

  defp row(prefix, n, minute) do
    %{
      "Id" => prefix <> String.pad_leading(Integer.to_string(n), 3, "0"),
      "Name" => "Account #{n}",
      "SystemModstamp" => stamp(minute)
    }
  end

  defp served_ids do
    receive do
      {:strict_bulk20, _soql, ids} -> ids
    after
      0 -> flunk("the transport served no job")
    end
  end

  test "a row committed late, below the batch's largest stamp, lands on the next run" do
    prefix = id_prefix()
    early = [row(prefix, 0, 0), row(prefix, 1, 10)]
    StrictTransport.stage(%{"Account" => early})

    assert {:ok, first} = sync(:lookback_account, nil, ~U[2026-03-01 09:11:00.000000Z])
    assert first.landed == 2
    assert served_ids() == [prefix <> "000", prefix <> "001"]

    # Resume from the largest stamp less the default 300 s lookback.
    assert first.cursor == %{"SystemModstamp" => stamp(5)}

    # Committed after the first query's snapshot, stamped before its
    # largest SystemModstamp (09:08 < 09:10).
    late = row(prefix, 2, 8)
    StrictTransport.stage(%{"Account" => early ++ [late]})

    assert {:ok, second} = sync(:lookback_account, first.cursor, ~U[2026-03-01 09:20:00.000000Z])

    # The overlap is re-served and writes nothing; the late row lands.
    assert served_ids() == [prefix <> "002", prefix <> "001"]
    assert second.landed == 1
    assert [_version] = Observations.history(prefix <> "002", :lookback_account)
    assert [_version] = Observations.history(prefix <> "001", :lookback_account)
    assert second.cursor == %{"SystemModstamp" => stamp(5)}
  end

  test "the lookback is per stream" do
    prefix = id_prefix()
    StrictTransport.stage(%{"Account" => [row(prefix, 0, 0), row(prefix, 1, 90)]})

    assert {:ok, %{cursor: cursor}} =
             sync(:lookback_wide, nil, ~U[2026-03-01 10:31:00.000000Z])

    assert cursor == %{"SystemModstamp" => stamp(30)}
    assert Info.stream(Host.Lookback, :salesforce, :lookback_wide).lookback_seconds == 3_600
    assert Info.stream(Host.Lookback, :salesforce, :lookback_account).lookback_seconds == 300
  end

  test "lookback 0 resumes strictly after the largest stamp (and misses a late row)" do
    prefix = id_prefix()
    early = [row(prefix, 0, 0), row(prefix, 1, 10)]
    StrictTransport.stage(%{"Account" => early})

    assert {:ok, first} = sync(:lookback_none, nil, ~U[2026-03-01 09:11:00.000000Z])
    assert first.cursor == %{"SystemModstamp" => stamp(10)}
    _ = served_ids()

    StrictTransport.stage(%{"Account" => early ++ [row(prefix, 2, 8)]})
    assert {:ok, second} = sync(:lookback_none, first.cursor, ~U[2026-03-01 09:20:00.000000Z])
    assert served_ids() == []
    assert second.landed == 0
  end

  test "the cursor never moves backwards when the overlap holds only older rows" do
    prefix = id_prefix()

    # The run resumes from 09:05; only a row stamped 09:06 is there now
    # (the row that set the earlier max has since left the result set).
    StrictTransport.stage(%{"Account" => [row(prefix, 0, 6)]})

    assert {:ok, %{cursor: cursor}} =
             sync(:lookback_account, %{"SystemModstamp" => stamp(5)}, ~U[2026-03-01 09:20:00Z])

    # 09:06 − 5 min = 09:01 would rewind; the cursor stays at 09:05.
    assert cursor == %{"SystemModstamp" => stamp(5)}
  end

  test "a batch cut by the limit still resumes by keyset, without lookback" do
    prefix = id_prefix()
    StrictTransport.stage(%{"Account" => for(n <- 0..4, do: row(prefix, n, n))})

    assert {:ok, %{cursor: cursor}} =
             sync(:lookback_account, nil, ~U[2026-03-01 09:20:00Z], limit: 2, max_batches: 1)

    assert cursor == %{"SystemModstamp" => stamp(1), "Id" => prefix <> "001"}
  end

  test "an empty batch after a full one reaches back from the keyset cursor" do
    prefix = id_prefix()
    rows = for n <- 0..3, do: row(prefix, n, 10 + n)
    StrictTransport.stage(%{"Account" => rows})

    # Two full batches of exactly `limit` rows, then an empty, complete one.
    assert {:ok, first} = sync(:lookback_account, nil, ~U[2026-03-01 09:20:00Z], limit: 2)
    assert first.batches == 3
    assert first.landed == 4

    # Not the keyset cursor {09:13, …003}: its stamp less the 300 s lookback.
    assert first.cursor == %{"SystemModstamp" => stamp(8)}

    # Committed after the run's snapshots, stamped before the last full
    # batch's largest stamp (09:12 < 09:13).
    late = row(prefix, 4, 12)
    StrictTransport.stage(%{"Account" => rows ++ [late]})

    assert {:ok, second} =
             sync(:lookback_account, first.cursor, ~U[2026-03-01 09:30:00Z], limit: 10)

    assert second.landed == 1
    assert [_version] = Observations.history(prefix <> "004", :lookback_account)
  end

  test "an empty, complete batch on a keyset cursor returns the plain cursor, reached back" do
    prefix = id_prefix()
    StrictTransport.stage(%{"Account" => for(n <- 0..1, do: row(prefix, n, 10 + n))})
    keyset = %{"SystemModstamp" => stamp(11), "Id" => prefix <> "001"}

    assert {:ok, %{cursor: cursor, landed: 0}} =
             sync(:lookback_account, keyset, ~U[2026-03-01 09:20:00Z], limit: 2)

    assert served_ids() == []
    assert cursor == %{"SystemModstamp" => stamp(6)}

    # A quiet stream stays on the plain cursor: it does not keep reaching back.
    StrictTransport.stage(%{"Account" => []})
    assert {:ok, %{cursor: ^cursor}} = sync(:lookback_account, cursor, ~U[2026-03-01 09:25:00Z])

    # Lookback 0: the plain cursor at the keyset's stamp.
    StrictTransport.stage(%{"Account" => []})

    assert {:ok, %{cursor: none}} =
             sync(:lookback_none, keyset, ~U[2026-03-01 09:20:00Z], limit: 2)

    assert none == %{"SystemModstamp" => stamp(11)}
  end
end
