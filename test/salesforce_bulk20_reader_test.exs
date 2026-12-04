# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20ReaderTest do
  @moduledoc """
  The Bulk 2.0 reader against the strict fixture transport
  (`Adapters.SalesforceBulk20.StrictTransport`: it answers the adapter's
  SOQL as an org would and serves quoted CSV in small chunks):

    * quoted result fields land intact;
    * a `limit` that cuts a tie of equal `SystemModstamp`s loses no row —
      every row lands exactly once across resumed runs;
    * datetime cursors are unquoted SOQL literals, string cursors quoted;
    * a stream's static `where` is ANDed with the cursor condition;
    * a source's `region_resolver` admits each row into its own region,
      and refuses and reports a row it cannot place.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport
  alias AshDiscreteBusinessEvents.Adapters.Sync
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord
  alias AshDiscreteBusinessEvents.Info

  @moduletag :db

  defmodule Residency do
    @moduledoc false

    # Synthetic: a country code on the row names its region.
    def by_country(%{"BillingCountry" => "ZZ"}, _table), do: :ca
    def by_country(%{"BillingCountry" => "XX"}, _table), do: raise("resolver bug")

    def by_country(%{"BillingCountry" => country}, table) do
      case Map.fetch(table, country) do
        {:ok, region} -> {:ok, region}
        :error -> {:error, {:unknown_country, country}}
      end
    end
  end

  defmodule Host.Reader do
    @moduledoc false
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :salesforce do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)

        stream :reader_account do
          select "SELECT Id, Name, SystemModstamp FROM Account"
        end

        stream :reader_won do
          select "SELECT Id, Name, StageName, SystemModstamp FROM Opportunity"
          where "StageName = 'Closed Won'"
        end

        stream :reader_closed do
          select "SELECT Id, StageName, SystemModstamp FROM Opportunity"
          where "StageName = 'Closed Won' OR StageName = 'Closed Lost'"
        end
      end

      source :salesforce_regional do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)
        regions([:ca])

        region_resolver(
          {AshDiscreteBusinessEvents.SalesforceBulk20ReaderTest.Residency, :by_country,
           [%{"US" => :us, "CA" => :ca, "FR" => :eu}]}
        )

        stream :reader_regional_account do
          select "SELECT Id, Name, BillingCountry, SystemModstamp FROM Account"
        end
      end
    end
  end

  # Records the SOQL it was asked for and serves nothing: for the query
  # text alone.
  defmodule Recording do
    @moduledoc false
    @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

    @impl true
    def create_query_job(_conn, soql, _opts) do
      send(self(), {:soql, soql})
      {:ok, "750R"}
    end

    @impl true
    def job_state(_conn, _job, _opts), do: {:ok, :completed}

    @impl true
    def download_results(_conn, _job, _opts), do: {:ok, %{records: [], pk_chunked?: false}}
  end

  # Serves the rows the test put in `:verbatim_rows`, whatever they are:
  # for rows no org would order.
  defmodule Verbatim do
    @moduledoc false
    @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

    @impl true
    def create_query_job(_conn, _soql, _opts), do: {:ok, "750V"}

    @impl true
    def job_state(_conn, _job, _opts), do: {:ok, :completed}

    @impl true
    def download_results(_conn, _job, _opts),
      do: {:ok, %{records: Process.get(:verbatim_rows), pk_chunked?: false}}
  end

  defmodule Auth do
    @moduledoc false
    def resolve(_source), do: {:ok, %{instance_url: "https://example.invalid", token: "t"}}
  end

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)
    :ok
  end

  defp sync(source_name, stream_name, opts) do
    source = Info.source(Host.Reader, source_name)

    Sync.run(
      Keyword.merge(
        [
          source: source,
          stream: Info.stream_of(source, stream_name),
          source_record: SourceRecord,
          cursor: nil,
          fetched_at: ~U[2026-03-02 08:00:00.000000Z],
          transport: StrictTransport,
          auth_provider: Auth
        ],
        opts
      )
    )
  end

  # A unique Salesforce-shaped id prefix per test: identity attributes
  # must not collide across concurrent tests.
  defp id_prefix do
    "001" <> String.pad_leading(Integer.to_string(System.unique_integer([:positive])), 9, "0")
  end

  defp stamp(minute) do
    ~U[2026-03-01 09:00:00.000Z] |> DateTime.add(minute, :minute) |> DateTime.to_iso8601()
  end

  defp row(prefix, n, minute, extra \\ %{}) do
    Map.merge(
      %{
        "Id" => prefix <> String.pad_leading(Integer.to_string(n), 3, "0"),
        "Name" => "Account #{n}",
        "SystemModstamp" => stamp(minute)
      },
      extra
    )
  end

  defp served_ids do
    receive do
      {:strict_bulk20, _soql, ids} -> ids
    after
      0 -> flunk("the transport served no job")
    end
  end

  defp landed_versions(ids, stream) do
    Enum.flat_map(ids, &Observations.history(&1, stream))
  end

  # ── 1. quoted CSV fields ──────────────────────────────────────────────

  describe "quoted result fields" do
    for line_ending <- ["\n", "\r\n"] do
      test "land intact through quoted CSV in 5-byte chunks (#{inspect(line_ending)} records)" do
        prefix = id_prefix()

        names = [
          "Acme, Inc.",
          "Line one\r\nline two",
          "Line one\nline two",
          ~s(The "North" site),
          "",
          ~s("),
          ~s("")
        ]

        rows =
          names
          |> Enum.with_index()
          |> Enum.map(fn {name, i} -> row(prefix, i, i, %{"Name" => name}) end)

        StrictTransport.stage(rows, chunk_bytes: 5, line_ending: unquote(line_ending))

        assert {:ok, %{landed: 7}} = sync(:salesforce, :reader_account, [])

        for {name, i} <- Enum.with_index(names) do
          id = prefix <> String.pad_leading(Integer.to_string(i), 3, "0")
          assert [version] = Observations.history(id, :reader_account)

          assert version.raw_payload == %{
                   "Id" => id,
                   "Name" => name,
                   "SystemModstamp" => stamp(i)
                 }
        end
      end
    end
  end

  # ── 2. ties at the cursor ─────────────────────────────────────────────

  describe "a limit that cuts a tie of equal SystemModstamps" do
    # 52 rows; rows 18..31 (14 of them) share one SystemModstamp, so
    # limits 5, 7 and 10 all cut inside the tie.
    defp tied_rows(prefix) do
      for n <- 0..51 do
        minute = if n in 18..31, do: 18, else: n
        row(prefix, n, minute)
      end
    end

    # One batch per run, resuming from the returned cursor, until a batch
    # comes back short.
    defp resumed_runs(stream, limit, cursor \\ nil, served \\ [], runs \\ 0) do
      assert runs < 60, "the runs never caught up"

      assert {:ok, summary} =
               sync(:salesforce, stream, cursor: cursor, limit: limit, max_batches: 1)

      ids = served_ids()
      served = served ++ ids

      if length(ids) < limit,
        do: {served, runs + 1},
        else: resumed_runs(stream, limit, summary.cursor, served, runs + 1)
    end

    for limit <- [5, 7, 10] do
      test "limit #{limit}: every row lands exactly once across resumed runs" do
        prefix = id_prefix()
        rows = tied_rows(prefix)
        StrictTransport.stage(Enum.shuffle(rows))

        {served, runs} = resumed_runs(:reader_account, unquote(limit))

        all_ids = Enum.map(rows, & &1["Id"])
        assert Enum.sort(served) == Enum.sort(all_ids), "every row served exactly once"
        assert runs == div(52, unquote(limit)) + 1

        versions = landed_versions(all_ids, :reader_account)
        assert length(versions) == 52
        assert versions |> Enum.map(& &1.external_id) |> Enum.uniq() |> length() == 52
      end
    end

    test "a tie larger than the limit still lands completely" do
      prefix = id_prefix()
      tie = for n <- 0..19, do: row(prefix, n, 5)
      later = for n <- 20..22, do: row(prefix, n, 6 + n)
      StrictTransport.stage(Enum.shuffle(tie ++ later))

      assert {:ok, %{landed: 23, batches: 8, cursor: cursor}} =
               sync(:salesforce, :reader_account, limit: 3)

      served = for _batch <- 1..8, id <- served_ids(), do: id
      all_ids = Enum.map(tie ++ later, & &1["Id"])
      assert Enum.sort(served) == Enum.sort(all_ids)

      # Caught up: the cursor is the last stamp alone, less the stream's
      # default 300 s lookback.
      assert cursor == %{"SystemModstamp" => stamp(23)}
      assert length(landed_versions(all_ids, :reader_account)) == 23
    end

    test "a cut batch resumes after its last row's SystemModstamp and Id" do
      prefix = id_prefix()
      StrictTransport.stage(for n <- 0..4, do: row(prefix, n, 1))

      assert {:ok, %{cursor: cursor}} =
               sync(:salesforce, :reader_account, limit: 2, max_batches: 1)

      assert cursor == %{"SystemModstamp" => stamp(1), "Id" => prefix <> "001"}

      assert {:ok, _} =
               sync(:salesforce, :reader_account,
                 cursor: cursor,
                 transport: Recording,
                 limit: 2,
                 max_batches: 1
               )

      assert_received {:soql, soql}

      assert soql ==
               "SELECT Id, Name, SystemModstamp FROM Account WHERE " <>
                 "(SystemModstamp > 2026-03-01T09:01:00.000Z OR " <>
                 "(SystemModstamp = 2026-03-01T09:01:00.000Z AND Id > '#{prefix}001')) " <>
                 "ORDER BY SystemModstamp, Id LIMIT 2"
    end

    test "a row without Id or SystemModstamp is refused before anything lands" do
      prefix = id_prefix()

      for broken <- [
            Map.delete(row(prefix, 1, 1), "SystemModstamp"),
            row(prefix, 1, 1, %{"Id" => ""})
          ] do
        Process.put(:verbatim_rows, [row(prefix, 0, 0), broken])

        assert {:error, %RuntimeError{message: message}} =
                 sync(:salesforce, :reader_account, transport: Verbatim)

        assert message =~ "without `Id` or `SystemModstamp`"
        assert Observations.history(prefix <> "000", :reader_account) == []
      end
    end
  end

  # ── 3. the datetime literal ───────────────────────────────────────────

  describe "the cursor literal" do
    defp soql_for(stream, cursor) do
      assert {:ok, _} = sync(:salesforce, stream, cursor: cursor, transport: Recording)
      assert_received {:soql, soql}
      soql
    end

    test "a datetime cursor is an unquoted ISO 8601 literal" do
      expected =
        "SELECT Id, Name, SystemModstamp FROM Account " <>
          "WHERE (SystemModstamp > 2026-03-01T09:18:00.000Z) ORDER BY SystemModstamp, Id"

      # As the API writes stamps, as an offset, as a DateTime: one literal.
      for value <- [
            "2026-03-01T09:18:00.000+0000",
            "2026-03-01T09:18:00.000Z",
            "2026-03-01T10:18:00.000+01:00",
            "2026-03-01T09:18:00Z",
            ~U[2026-03-01 09:18:00Z],
            ~U[2026-03-01 09:18:00.000000Z]
          ] do
        assert soql_for(:reader_account, %{"SystemModstamp" => value}) == expected,
               "cursor value #{inspect(value)}"
      end

      refute soql_for(:reader_account, %{"SystemModstamp" => "2026-03-01T09:18:00.000Z"}) =~ "'"
    end

    test "milliseconds survive; finer precision cannot exist in a stamp and is cut" do
      assert soql_for(:reader_account, %{"SystemModstamp" => ~U[2026-03-01 09:18:00.123456Z]}) =~
               "SystemModstamp > 2026-03-01T09:18:00.123Z"
    end

    test "a string cursor stays a quoted, escaped literal" do
      assert soql_for(:reader_account, %{"SystemModstamp" => "not-a-datetime"}) =~
               "WHERE (SystemModstamp > 'not-a-datetime')"

      assert soql_for(:reader_account, %{"SystemModstamp" => "O'Brien \\ x"}) =~
               ~S"WHERE (SystemModstamp > 'O\'Brien \\ x')"
    end

    test "the strict transport accepts the literal and refuses a quoted datetime" do
      prefix = id_prefix()
      StrictTransport.stage([row(prefix, 0, 0), row(prefix, 1, 30)])

      assert {:ok, %{landed: 1}} =
               sync(:salesforce, :reader_account,
                 cursor: %{"SystemModstamp" => "2026-03-01T09:10:00.000+0000"}
               )

      assert served_ids() == [prefix <> "001"]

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

  # ── 4. static stream filters ──────────────────────────────────────────

  describe "a stream's static where" do
    test "is read back from the DSL" do
      assert Info.stream(Host.Reader, :salesforce, :reader_won).where ==
               "StageName = 'Closed Won'"

      assert Info.stream(Host.Reader, :salesforce, :reader_account).where == nil
    end

    test "without a cursor: WHERE (<where>)" do
      assert soql_for(:reader_won, nil) ==
               "SELECT Id, Name, StageName, SystemModstamp FROM Opportunity " <>
                 "WHERE (StageName = 'Closed Won') ORDER BY SystemModstamp, Id"
    end

    test "with a cursor: WHERE (<where>) AND (<cursor>)" do
      assert soql_for(:reader_won, %{"SystemModstamp" => "2026-03-01T09:18:00.000+0000"}) ==
               "SELECT Id, Name, StageName, SystemModstamp FROM Opportunity " <>
                 "WHERE (StageName = 'Closed Won') AND (SystemModstamp > 2026-03-01T09:18:00.000Z) " <>
                 "ORDER BY SystemModstamp, Id"
    end

    test "an OR in the where stays inside its parentheses" do
      assert soql_for(:reader_closed, %{"SystemModstamp" => ~U[2026-03-01 09:18:00Z]}) ==
               "SELECT Id, StageName, SystemModstamp FROM Opportunity " <>
                 "WHERE (StageName = 'Closed Won' OR StageName = 'Closed Lost') " <>
                 "AND (SystemModstamp > 2026-03-01T09:18:00.000Z) ORDER BY SystemModstamp, Id"
    end

    test "only matching rows land, across cut batches and ties" do
      prefix = id_prefix()

      rows =
        for n <- 0..19 do
          stage = if rem(n, 2) == 0, do: "Closed Won", else: "Prospecting"
          row(prefix, n, if(n in 4..11, do: 4, else: n), %{"StageName" => stage})
        end

      StrictTransport.stage(rows,
        conditions: %{"StageName = 'Closed Won'" => &(&1["StageName"] == "Closed Won")}
      )

      assert {:ok, %{landed: 10}} = sync(:salesforce, :reader_won, limit: 3)

      won = for r <- rows, r["StageName"] == "Closed Won", do: r["Id"]
      lost = for r <- rows, r["StageName"] != "Closed Won", do: r["Id"]
      assert length(landed_versions(won, :reader_won)) == 10
      assert landed_versions(lost, :reader_won) == []
    end
  end

  # ── 5. region per record ──────────────────────────────────────────────

  describe "a source with a region_resolver" do
    test "is read back from the DSL" do
      source = Info.source(Host.Reader, :salesforce_regional)
      assert source.regions == [:ca]
      assert {Residency, :by_country, [_table]} = source.region_resolver

      plain = Info.source(Host.Reader, :salesforce)
      assert plain.regions == []
      assert plain.region_resolver == nil
    end

    test "lands each row in its own region and refuses, and reports, the rest" do
      prefix = id_prefix()

      rows = [
        row(prefix, 0, 0, %{"BillingCountry" => "US"}),
        row(prefix, 1, 1, %{"BillingCountry" => "CA"}),
        # a region the source does not allow
        row(prefix, 2, 2, %{"BillingCountry" => "FR"}),
        # the resolver errors
        row(prefix, 3, 3, %{"BillingCountry" => ""}),
        # the resolver answers something that is not `{:ok, _}`/`{:error, _}`
        row(prefix, 4, 4, %{"BillingCountry" => "ZZ"})
      ]

      StrictTransport.stage(rows)

      assert {:ok, summary} = sync(:salesforce_regional, :reader_regional_account, [])
      assert summary.landed == 2

      assert summary.refused == [
               %{external_id: prefix <> "002", reason: {:region_not_allowed, :eu}},
               %{external_id: prefix <> "003", reason: {:resolver_error, {:unknown_country, ""}}},
               %{external_id: prefix <> "004", reason: {:invalid_resolver_return, :ca}}
             ]

      assert [us] = Observations.history(prefix <> "000", :reader_regional_account)
      assert {us.region, us.residency_tag} == {:us, "us"}

      assert [ca] = Observations.history(prefix <> "001", :reader_regional_account)
      assert {ca.region, ca.residency_tag} == {:ca, "ca"}

      # Refused rows land nowhere: not in the source's region, not anywhere.
      for n <- ["002", "003", "004"] do
        assert Observations.history(prefix <> n, :reader_regional_account) == []
      end

      # The cursor moved past the refused rows (the last stamp, less the
      # 300 s lookback); the report is the record.
      assert summary.cursor == %{"SystemModstamp" => stamp(-1)}
    end

    test "a resolver that raises fails the run before its batch lands anything" do
      prefix = id_prefix()

      StrictTransport.stage([
        row(prefix, 0, 0, %{"BillingCountry" => "US"}),
        row(prefix, 1, 1, %{"BillingCountry" => "XX"})
      ])

      assert {:error, %RuntimeError{message: "resolver bug"}} =
               sync(:salesforce_regional, :reader_regional_account, [])

      assert Observations.history(prefix <> "000", :reader_regional_account) == []
    end

    test "a run-wide :region or :residency_tag is refused" do
      StrictTransport.stage([])

      for opt <- [region: :ca, residency_tag: "ca"] do
        assert {:error, %ArgumentError{message: message}} =
                 sync(:salesforce_regional, :reader_regional_account, [opt])

        assert message =~ "region_resolver"
      end
    end

    test "without a resolver, every row lands in the source's region (today's behaviour)" do
      prefix = id_prefix()
      StrictTransport.stage([row(prefix, 0, 0), row(prefix, 1, 1)])

      assert {:ok, %{landed: 2, refused: []}} = sync(:salesforce, :reader_account, [])

      for n <- ["000", "001"] do
        assert [version] = Observations.history(prefix <> n, :reader_account)
        assert {version.region, version.residency_tag} == {:us, "us"}
      end
    end

    test "declaring regions without a resolver fails compilation" do
      assert_raise Spark.Error.DslError, ~r/`regions` without a `region_resolver`/, fn ->
        defmodule Host.RegionsWithoutResolver do
          use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

          business_events do
            source :salesforce do
              adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
              region(:us)
              regions([:ca])
            end
          end
        end
      end
    end
  end
end
