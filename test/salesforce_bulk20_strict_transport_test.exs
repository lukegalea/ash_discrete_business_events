# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20StrictTransportTest do
  @moduledoc """
  `Adapters.SalesforceBulk20.StrictTransport`, the public fixture
  transport, driven through the adapter: rows per object, `WHERE`
  expressions it evaluates itself (comparisons, `null`, `LAST_N_DAYS`,
  nested parentheses), strict fields, `query` versus `queryAll`, field
  projection, the keyset cursor, `LIMIT`, result paging and job polling
  — and the queries it refuses.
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

  defp stamp(minute), do: row("x", minute)["SystemModstamp"]

  defp stage_accounts(rows, opts \\ []), do: StrictTransport.stage(%{"Account" => rows}, opts)

  defp ids(batch), do: Enum.map(batch.records, & &1["Id"])

  # The ids a WHERE selects among the staged accounts.
  defp selected(where) do
    assert {:ok, batch} = fetch(stream(where: where)), where
    ids(batch)
  end

  defp malformed(where) do
    assert {:error, {:malformed_query, message}} = fetch(stream(where: where))
    message
  end

  describe "rows per object" do
    setup do
      StrictTransport.stage(%{
        "Account" => [row("001A", 0), row("001B", 1)],
        "Contact" => [
          row("003A", 2, %{"LastName" => "Doe"}),
          row("003B", 3, %{"LastName" => "Roe"}),
          row("003C", 4, %{"LastName" => "Poe"})
        ]
      })
    end

    test "each query is answered from the rows staged under its FROM object" do
      assert {:ok, accounts} = fetch(stream([]))
      assert ids(accounts) == ["001A", "001B"]

      contacts = stream(select: "SELECT Id, LastName, SystemModstamp FROM Contact")
      assert {:ok, batch} = fetch(contacts)
      assert ids(batch) == ["003A", "003B", "003C"]
      assert Enum.map(batch.records, & &1["LastName"]) == ["Doe", "Roe", "Poe"]

      assert {:ok, batch} = fetch(%{contacts | where: "LastName != 'Roe'"})
      assert ids(batch) == ["003A", "003C"]
    end

    test "an object nothing is staged under is refused as Salesforce refuses an unknown sObject" do
      soql = "SELECT Id, SystemModstamp FROM Opportunity ORDER BY SystemModstamp, Id"

      assert {:error, {:job_create_failed, 400, [%{"errorCode" => "INVALID_TYPE"} = error]}} =
               StrictTransport.create_query_job(nil, soql, [])

      assert Map.keys(error) |> Enum.sort() == ["errorCode", "message"]
      assert error["message"] =~ "sObject type 'Opportunity' is not supported"
      assert error["message"] =~ soql

      # Through the adapter the refusal arrives unchanged.
      assert {:error, {:job_create_failed, 400, [%{"errorCode" => "INVALID_TYPE"}]}} =
               fetch(stream(select: "SELECT Id, SystemModstamp FROM Opportunity"))
    end

    test "rows must be staged as a list per object" do
      assert_raise ArgumentError, ~r/takes %\{"<sObject>" => \[row\]\}/, fn ->
        StrictTransport.stage(%{"Account" => row("001A", 0)})
      end
    end
  end

  describe "strict fields" do
    setup do
      StrictTransport.stage(
        %{
          "Account" => [row("001A", 0), row("001B", 1, %{"Industry" => "Retail"})],
          "Contact" => [row("003A", 2, %{"LastName" => "Doe"})]
        },
        strict_fields: true
      )
    end

    test "a selected field no staged row has is refused with Salesforce's INVALID_FIELD" do
      assert {:error, {:job_create_failed, 400, [%{"errorCode" => "INVALID_FIELD"} = error]}} =
               fetch(stream(select: "SELECT Id, Name, Foo, SystemModstamp FROM Account"))

      assert error["message"] =~ "No such column 'Foo' on entity 'Account'."
      assert error["message"] =~ "SELECT Id, Name, Foo, SystemModstamp FROM Account"
      assert error["message"] =~ "ERROR at Row:1:Column:18"
    end

    test "a field is present when any one staged row has it" do
      assert {:ok, batch} =
               fetch(stream(select: "SELECT Id, Industry, SystemModstamp FROM Account"))

      assert Enum.map(batch.records, & &1["Industry"]) == ["", "Retail"]
    end

    test "fields are checked against the queried object's rows only" do
      assert {:error, {:job_create_failed, 400, [%{"errorCode" => "INVALID_FIELD"} = error]}} =
               fetch(stream(select: "SELECT Id, LastName, SystemModstamp FROM Account"))

      assert error["message"] =~ "No such column 'LastName' on entity 'Account'."

      assert {:ok, _} = fetch(stream(select: "SELECT Id, LastName, SystemModstamp FROM Contact"))
    end

    test "a field named in a WHERE condition is checked too" do
      for where <- [
            "Ghost = 'x'",
            "(Name = 'a' OR (Ghost != null AND Name = 'b'))",
            "NOT Ghost = 1"
          ] do
        assert {:error, {:job_create_failed, 400, [%{"errorCode" => "INVALID_FIELD"} = error]}} =
                 fetch(stream(where: where)),
               where

        assert error["message"] =~ "No such column 'Ghost' on entity 'Account'."
      end

      assert {:ok, batch} = fetch(stream(where: "Industry = 'Retail'"))
      assert ids(batch) == ["001B"]
    end

    test "a declared field counts as present" do
      StrictTransport.stage(%{"Account" => [row("001A", 0)]},
        strict_fields: true,
        fields: %{"Account" => ["Foo"]}
      )

      assert {:ok, batch} = fetch(stream(select: "SELECT Id, Foo, SystemModstamp FROM Account"))
      assert batch.records == [%{"Id" => "001A", "Foo" => "", "SystemModstamp" => stamp(0)}]
    end

    test "an object staged with no rows needs its fields declared" do
      assert_raise ArgumentError,
                   ~r/declare them with `fields: %\{"Account" => \[\.\.\.\]\}`/,
                   fn ->
                     StrictTransport.stage(%{"Account" => []}, strict_fields: true)
                   end

      StrictTransport.stage(%{"Account" => []},
        strict_fields: true,
        fields: %{"Account" => ~w(Id Name SystemModstamp)}
      )

      assert {:ok, batch} = fetch(stream([]))
      assert batch.records == []
    end

    test "declaring fields for an object nothing is staged under raises" do
      assert_raise ArgumentError, ~r/names objects nothing is staged under/, fn ->
        StrictTransport.stage(%{"Account" => [row("001A", 0)]}, fields: %{"Contact" => ["Id"]})
      end
    end

    test "without the option a missing field is empty and a WHERE on it sees null" do
      stage_accounts([row("001A", 0), row("001B", 1, %{"Industry" => "Retail"})])

      assert {:ok, batch} = fetch(stream(select: "SELECT Id, Ghost, SystemModstamp FROM Account"))
      assert Enum.map(batch.records, & &1["Ghost"]) == ["", ""]
      assert selected("Ghost = null") == ["001A", "001B"]
      assert selected("Ghost != null") == []
    end
  end

  describe "WHERE" do
    setup do
      stage_accounts([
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
            {"IsDeleted = false", ["001A", "001B", "001C", "001D"]},
            {~S"StageName = 'O\'Brien \\ Co'", ["001C"]}
          ] do
        assert {:ok, batch} = fetch(stream(where: where))
        assert ids(batch) == expected, "where #{where}"
      end
    end

    test "= null and != null: a field is null when absent, nil or empty" do
      stage_accounts([
        row("001A", 0),
        row("001B", 1, %{"Amount" => ""}),
        row("001C", 2, %{"Amount" => nil}),
        row("001D", 3) |> Map.delete("Amount")
      ])

      assert selected("Amount = null") == ["001B", "001C", "001D"]
      assert selected("Amount != null") == ["001A"]
      assert selected("Amount != null AND Name = 'Account 001A'") == ["001A"]
      assert selected("NOT Amount = null") == ["001A"]
      assert selected("Amount != 100") == ["001B", "001C", "001D"]
    end

    test "keywords and parentheses inside a quoted string are text" do
      stage_accounts([
        row("001A", 0, %{"Name" => "a AND b OR (c)"}),
        row("001B", 1, %{"Name" => "x)"}),
        row("001C", 2)
      ])

      assert selected("Name = 'a AND b OR (c)'") == ["001A"]
      assert selected("(Name = 'x)' OR Name = 'a AND b OR (c)')") == ["001A", "001B"]
    end

    test "numbers compare as numbers, dates and datetimes as instants" do
      stage_accounts([
        row("001A", 0, %{"Amount" => "9.5", "CloseDate" => "2026-01-31"}),
        row("001B", 1, %{"Amount" => "10", "CloseDate" => "2026-02-01"}),
        row("001C", 2, %{"Amount" => "100.0", "CloseDate" => "2026-02-02"})
      ])

      assert selected("Amount < 10") == ["001A"]
      assert selected("Amount >= 10") == ["001B", "001C"]
      assert selected("Amount = 100") == ["001C"]
      assert selected("CloseDate > 2026-02-01") == ["001C"]
      assert selected("CloseDate <= 2026-02-01") == ["001A", "001B"]
      assert selected("SystemModstamp >= 2026-03-01T09:01:00+00:00") == ["001B", "001C"]
      assert selected("SystemModstamp < 2026-03-01T10:01:00.000+01:00") == ["001A"]
      assert selected("SystemModstamp < 2026-03-01T04:01:00Z") == []
    end

    test "a datetime literal's offset is Z or ±hh:mm, as SOQL documents" do
      for where <- [
            "SystemModstamp >= 2026-03-01T09:01:00+0000",
            "SystemModstamp >= 2026-03-01T09:01:00",
            "SystemModstamp >= 2026-03-01T09:01:00+00"
          ] do
        assert malformed(where) =~ "not a dateTime literal", where
      end
    end

    test "strings compare case-insensitively, as SOQL compares them" do
      stage_accounts([
        row("001A", 0, %{"Name" => "apple"}),
        row("001B", 1, %{"Name" => "Banana"}),
        row("001C", 2, %{"Name" => "CHERRY"})
      ])

      assert selected("Name = 'APPLE'") == ["001A"]
      assert selected("Name = 'banana'") == ["001B"]
      assert selected("Name != 'cherry'") == ["001A", "001B"]
      assert selected("Name < 'b'") == ["001A"]
      assert selected("Name >= 'BANANA'") == ["001B", "001C"]
      assert selected("IsDeleted = FALSE") == ["001A", "001B", "001C"]
    end

    test "SOQL's string escapes become their characters" do
      stage_accounts([
        row("001A", 0, %{"Name" => "line\nbreak"}),
        row("001B", 1, %{"Name" => "tab\there"}),
        row("001C", 2, %{"Name" => ~S(say "hi")}),
        row("001D", 3, %{"Name" => ~S(back\slash)}),
        row("001E", 4, %{"Name" => "it's"}),
        row("001F", 5, %{"Name" => "café"}),
        row("001G", 6, %{"Name" => "cr\rff\fbs\b"})
      ])

      for {where, expected} <- [
            {~S"Name = 'line\nbreak'", ["001A"]},
            {~S"Name = 'line\Nbreak'", ["001A"]},
            {~S"Name = 'tab\there'", ["001B"]},
            {~S(Name = 'say \"hi\"'), ["001C"]},
            {~S"Name = 'back\\slash'", ["001D"]},
            {~S"Name = 'it\'s'", ["001E"]},
            {~S"Name = 'caf\u00e9'", ["001F"]},
            {~S"Name = 'cr\rff\fbs\b'", ["001G"]},
            {~S"Name = 'CR\RFF\FBS\B'", ["001G"]}
          ] do
        assert selected(where) == expected, where
      end
    end

    test "any other escape is refused, as SOQL refuses it" do
      for {where, sequence} <- [
            {~S"Name = 'a\qb'", ~S"\q"},
            {~S"Name = 'a\_b'", ~S"\_"},
            {~S"Name = 'a\%b'", ~S"\%"},
            {~S"Name = 'a\U00e9'", ~S"\U"},
            {~S"Name = 'a\u00'", ~S"\u00"},
            {~S"Name = 'a\uD800'", ~S"\uD800"}
          ] do
        assert malformed(where) =~ "Illegal character sequence '#{sequence}'", where
      end
    end

    test "combines with the cursor condition" do
      assert {:ok, batch} =
               fetch(stream(where: "StageName != 'Closed Won'"), %{
                 "SystemModstamp" => "2026-03-01T09:01:00.000Z"
               })

      assert ids(batch) == ["001C", "001D"]
    end

    test "a registered predicate answers its exact condition, at any depth" do
      stage_accounts([row("001A", 0), row("001B", 1)],
        conditions: %{
          "Name LIKE 'Account 001B%'" => &String.starts_with?(&1["Name"], "Account 001B")
        }
      )

      assert selected("Name LIKE 'Account 001B%'") == ["001B"]
      assert selected("(Name LIKE 'Account 001B%')") == ["001B"]
      assert selected("Name = 'x' OR ((Name LIKE 'Account 001B%') AND Amount = 100)") == ["001B"]
      assert selected("NOT (Name LIKE 'Account 001B%')") == ["001A"]
    end
  end

  describe "boolean expressions" do
    setup do
      stage_accounts([
        row("001A", 0, %{"StageName" => "Closed Won", "Amount" => "1", "Name" => "x"}),
        row("001B", 1, %{"StageName" => "Closed Won", "Amount" => "2", "Name" => "y"}),
        row("001C", 2, %{"StageName" => "Closed Lost", "Amount" => "1", "Name" => "x"}),
        row("001D", 3, %{"StageName" => "Closed Lost", "Amount" => "2", "Name" => "y"})
      ])
    end

    test "nested parentheses mix AND and OR" do
      for {where, expected} <- [
            {"(StageName = 'Closed Won' AND Amount = 1) OR (StageName = 'Closed Lost' AND Amount = 2)",
             ["001A", "001D"]},
            {"StageName = 'Closed Won' AND (Amount = 1 OR Name = 'y')", ["001A", "001B"]},
            {"(StageName = 'Closed Won' OR (Amount = 1 AND Name = 'x')) AND (Amount = 2 OR Name = 'x')",
             ["001A", "001B", "001C"]},
            {"((((Amount = 1))))", ["001A", "001C"]},
            {"(Amount = 1 OR Amount = 2) AND ((Name = 'x' OR Name = 'z') AND (StageName != 'Closed Lost' OR Amount = 2))",
             ["001A"]},
            {"Amount = 1 and Name = 'x' and StageName = 'Closed Lost'", ["001C"]}
          ] do
        assert selected(where) == expected, "where #{where}"
        # The adapter wraps the stream's where in parentheses: same answer.
        assert selected("(" <> where <> ")") == expected, "where (#{where})"
      end
    end

    test "NOT negates a comparison or a group, and binds tighter than AND" do
      assert selected("NOT Amount = 1") == ["001B", "001D"]
      assert selected("NOT (Amount = 1 OR Name = 'y')") == []
      assert selected("NOT (Amount = 1 AND Name = 'x')") == ["001B", "001D"]
      assert selected("NOT Amount = 1 AND Name = 'y'") == ["001B", "001D"]
      assert selected("NOT NOT Amount = 1") == ["001A", "001C"]
    end

    test "AND and OR at one level without parentheses are refused, as SOQL refuses them" do
      for where <- [
            "Amount = 1 AND Name = 'x' OR StageName = 'Closed Won'",
            "Amount = 1 OR Name = 'x' AND StageName = 'Closed Won'",
            "(Amount = 1 AND Name = 'x' OR Amount = 2)",
            "StageName = 'A' OR StageName = 'B' AND Amount = 1"
          ] do
        message = malformed(where)
        assert message =~ ~r/unexpected token: '(AND|OR)'/, where
        assert message =~ "parenthesise", where
      end

      # Parenthesised, the same expression is fine.
      assert selected("(Amount = 1 AND Name = 'x') OR StageName = 'Closed Won'") ==
               ["001A", "001B", "001C"]
    end

    test "malformed parentheses are refused" do
      for where <- ["(Amount = 1", "Amount = 1)", "()", "(Amount = 1))", "Amount = 1 AND"] do
        assert {:error, {:malformed_query, _}} = fetch(stream(where: where)), where
      end
    end

    test "a condition it cannot read is refused, never ignored" do
      for where <- [
            "StageName LIKE 'Closed%'",
            "StageName IN ('Closed Won', 'Closed Lost')",
            "Account.Name = 'x'",
            "Amount = 1 AND StageName LIKE 'x'",
            "(Amount = 1 OR (Name = 'x' AND Industry INCLUDES ('a')))",
            "Amount > null",
            "IsDeleted > true",
            "Amount = LAST_N_MONTHS:3",
            "Amount = 'x",
            "Amount == 1"
          ] do
        assert {:error, {:malformed_query, message}} = fetch(stream(where: where)), where
        assert message =~ ~r/condition|unterminated|unexpected/, where
      end

      assert malformed("Amount = 1 AND StageName LIKE 'x'") =~ "unknown condition: StageName LIKE"
    end

    test "a quoted datetime or date is refused, as SOQL refuses it" do
      for where <- ["CreatedDate > '2026-03-01T09:00:00.000Z'", "CloseDate = '2026-03-01'"] do
        assert malformed(where) =~ "should not be enclosed in quotes"
      end
    end
  end

  describe "field types" do
    defp mismatch(field, type, quotes \\ "should not be") do
      "value of filter criterion for field '#{field}' must be of type #{type} and " <>
        "#{quotes} enclosed in quotes"
    end

    defp typed_rows do
      [
        row("001A", 0, %{
          "CreatedDate" => "2026-03-01T09:00:00.000Z",
          "CloseDate" => "2026-03-01",
          "IsClosed" => "false",
          "Due" => "2026-03-01"
        }),
        row("001B", 1, %{
          "CreatedDate" => "2026-03-02T09:00:00.000+0000",
          "CloseDate" => "2026-03-02",
          "IsClosed" => "true",
          "Due" => "2026-03-02T10:00:00.000Z"
        })
      ]
    end

    test "declared with field_types:, a literal of another type is refused with Salesforce's message" do
      stage_accounts(typed_rows(),
        today: ~D[2026-03-02],
        field_types: %{
          "Account" => %{
            "CreatedDate" => :datetime,
            "CloseDate" => :date,
            "Amount" => :number,
            "IsClosed" => :boolean,
            "Name" => :string
          }
        }
      )

      for {where, message} <- [
            {"CreatedDate > 2026-03-01", mismatch("CreatedDate", "dateTime")},
            {"CreatedDate > '2026-03-01T00:00:00Z'", mismatch("CreatedDate", "dateTime")},
            {"CloseDate = 2026-03-01T00:00:00Z", mismatch("CloseDate", "date")},
            {"Amount = '100'", mismatch("Amount", "double")},
            {"IsClosed = 'true'", mismatch("IsClosed", "boolean")},
            {"Name = 5", mismatch("Name", "string", "should be")}
          ] do
        assert malformed(where) == message, where
      end

      for {where, expected} <- [
            {"CreatedDate > 2026-03-01T12:00:00Z", ["001B"]},
            {"CreatedDate = LAST_N_DAYS:0", ["001B"]},
            {"CloseDate = 2026-03-01", ["001A"]},
            {"CloseDate = LAST_N_DAYS:1", ["001A", "001B"]},
            {"Amount = 100", ["001A", "001B"]},
            {"IsClosed = true", ["001B"]},
            {"Name = 'account 001a'", ["001A"]},
            {"Amount = null", []}
          ] do
        assert selected(where) == expected, where
      end
    end

    test "without field_types:, a field whose values are all datetimes or all dates is typed" do
      stage_accounts(typed_rows())

      assert malformed("CreatedDate > 2026-01-01") == mismatch("CreatedDate", "dateTime")
      assert malformed("CloseDate > 2026-01-01T00:00:00Z") == mismatch("CloseDate", "date")

      assert selected("CreatedDate > 2026-03-01T12:00:00Z") == ["001B"]
      assert selected("CloseDate > 2026-03-01") == ["001B"]

      # Numbers and booleans are never inferred: a text field can hold them.
      assert selected("Amount = '100'") == ["001A", "001B"]
      assert selected("IsClosed = 'TRUE'") == ["001B"]

      # Values of mixed shape are not typed: a date compares with the date part.
      assert selected("Due = 2026-03-02") == ["001B"]
    end

    test "a declared type wins over the rows" do
      stage_accounts(typed_rows(), field_types: %{"Account" => %{"CloseDate" => :string}})

      assert selected("CloseDate = '2026-03-02'") == ["001B"]
      assert malformed("CloseDate = 2026-03-02") == mismatch("CloseDate", "string", "should be")
    end

    test "an unknown type, or an object nothing is staged under, raises" do
      assert_raise ArgumentError, ~r/`field_types:` Account.Name is :text/, fn ->
        stage_accounts(typed_rows(), field_types: %{"Account" => %{"Name" => :text}})
      end

      assert_raise ArgumentError, ~r/`field_types:` names objects nothing is staged/, fn ->
        stage_accounts(typed_rows(), field_types: %{"Contact" => %{"Name" => :string}})
      end
    end
  end

  describe "LAST_N_DAYS" do
    # Window for `today: 2026-03-10` and n = 3: 2026-03-07T00:00:00Z
    # through the end of 2026-03-10.
    @today ~D[2026-03-10]

    defp stage_created(rows, opts \\ [today: @today]) do
      rows
      |> Enum.with_index()
      |> Enum.map(fn {{id, created}, i} -> row(id, i, %{"CreatedDate" => created}) end)
      |> stage_accounts(opts)
    end

    test "a datetime field: the start of the day n days back through the end of today, UTC" do
      stage_created([
        {"001A", "2026-03-06T23:59:59.999Z"},
        {"001B", "2026-03-07T00:00:00.000Z"},
        {"001C", "2026-03-08T12:00:00.000Z"},
        {"001D", "2026-03-10T23:59:59.999Z"},
        {"001E", "2026-03-11T00:00:00.000Z"},
        # Offsets are converted to UTC first: 03-06T23:00Z, 03-11T01:30Z.
        {"001F", "2026-03-07T01:00:00.000+0200"},
        {"001G", "2026-03-10T23:30:00.000-0200"},
        {"001H", "2026-03-07T01:00:00.000-0200"},
        {"001I", ""}
      ])

      assert selected("CreatedDate = LAST_N_DAYS:3") == ["001B", "001C", "001D", "001H"]
      assert selected("CreatedDate = LAST_N_DAYS:0") == ["001D"]

      assert selected("CreatedDate = LAST_N_DAYS:4") == [
               "001A",
               "001B",
               "001C",
               "001D",
               "001F",
               "001H"
             ]
    end

    test "a date field: the dates from today minus n through today" do
      stage_created([
        {"001A", "2026-03-06"},
        {"001B", "2026-03-07"},
        {"001C", "2026-03-10"},
        {"001D", "2026-03-11"}
      ])

      assert selected("CreatedDate = LAST_N_DAYS:3") == ["001B", "001C"]
      assert selected("CreatedDate = LAST_N_DAYS:0") == ["001C"]
      assert selected("CreatedDate = LAST_N_DAYS:1") == ["001C"]
      assert selected("CreatedDate = LAST_N_DAYS:365") == ["001A", "001B", "001C"]
    end

    test "it combines with other conditions, NOT and the window crossing a month or year" do
      stage_created(
        [{"001A", "2025-12-31T10:00:00Z"}, {"001B", "2026-01-01T10:00:00Z"}],
        today: ~D[2026-01-02]
      )

      assert selected("CreatedDate = LAST_N_DAYS:2") == ["001A", "001B"]
      assert selected("CreatedDate = LAST_N_DAYS:1") == ["001B"]
      assert selected("(CreatedDate = LAST_N_DAYS:2) AND Name = 'Account 001B'") == ["001B"]
      assert selected("NOT CreatedDate = LAST_N_DAYS:1") == ["001A"]
    end

    test "without a staged today it is refused; the wall clock is never read" do
      stage_created([{"001A", "2026-03-10"}], [])

      message = malformed("CreatedDate = LAST_N_DAYS:3")
      assert message =~ "LAST_N_DAYS:3"
      assert message =~ "today:"

      assert malformed("(Name = 'x' OR CreatedDate = LAST_N_DAYS:0)") =~ "today:"
    end

    test "<, <=, > and >= compare with the range's ends; != is refused" do
      stage_created([
        {"001A", "2026-03-06"},
        {"001B", "2026-03-07"},
        {"001C", "2026-03-10"},
        {"001D", "2026-03-11"}
      ])

      # The range for n = 3 is 2026-03-07 through 2026-03-10.
      assert selected("CreatedDate = LAST_N_DAYS:3") == ["001B", "001C"]
      assert selected("CreatedDate < LAST_N_DAYS:3") == ["001A"]
      assert selected("CreatedDate > LAST_N_DAYS:3") == ["001D"]
      assert selected("CreatedDate <= LAST_N_DAYS:3") == ["001A", "001B", "001C"]
      assert selected("CreatedDate >= LAST_N_DAYS:3") == ["001B", "001C", "001D"]

      assert malformed("CreatedDate != LAST_N_DAYS:3") =~ "unknown condition"
    end

    test "days are counted in the staged time zone, UTC by default" do
      rows = [
        # 2026-03-06 22:00 in Toronto (EST, UTC-5)
        {"001A", "2026-03-07T03:00:00.000Z"},
        # 2026-03-10 23:00 in Toronto (EDT, UTC-4)
        {"001B", "2026-03-11T03:00:00.000Z"}
      ]

      stage_created(rows)
      assert selected("CreatedDate = LAST_N_DAYS:3") == ["001A"]

      stage_created(rows, today: @today, time_zone: "America/Toronto")
      assert selected("CreatedDate = LAST_N_DAYS:3") == ["001B"]
    end

    test "an unknown time zone is refused when staged" do
      assert_raise ArgumentError, ~r/`time_zone:` "Mars\/Olympus"/, fn ->
        stage_accounts([], time_zone: "Mars/Olympus")
      end
    end

    test "today must be a Date" do
      assert_raise ArgumentError, ~r/`today:` must be a Date/, fn ->
        stage_accounts([], today: "2026-03-10")
      end
    end
  end

  describe "query and queryAll" do
    setup do
      StrictTransport.stage(%{
        "Task" => [
          row("00TA", 0),
          row("00TB", 1, %{"IsDeleted" => "true"}),
          row("00TC", 2, %{"IsArchived" => "true"})
        ]
      })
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
    stage_accounts([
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
    stage_accounts([row("001B", 5), row("001A", 5), row("001C", 1, %{"Name" => nil})])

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
    stage_accounts(for id <- ~w(001A 001B 001C 001D), do: row(id, 7))

    assert {:ok, first} = fetch(stream([]), nil, limit: 3)
    assert ids(first) == ["001A", "001B", "001C"]
    refute first.complete?

    assert {:ok, second} = fetch(stream([]), first.next_cursor, limit: 3)
    assert ids(second) == ["001D"]
    assert second.complete?
  end

  test "results are paged; more than one page is a chunked job" do
    stage_accounts(for(n <- 1..5, do: row("001#{n}", n)), page_size: 2)

    assert {:ok, batch} = fetch(stream([]))
    assert ids(batch) == ["0011", "0012", "0013", "0014", "0015"]
    assert batch.pk_chunked?
    assert_received {:strict_bulk20, _soql, ["0011", "0012", "0013", "0014", "0015"]}

    stage_accounts([row("0011", 1)], page_size: 2)
    assert {:ok, %{pk_chunked?: false}} = fetch(stream([]))
  end

  test "a job may stay in progress for some polls, or forever" do
    stage_accounts([row("001A", 0)], polls_before_complete: 2)
    assert {:ok, batch} = fetch(stream([]))
    assert ids(batch) == ["001A"]
    # 1 create + 3 polls + 1 download.
    assert batch.api_calls_used == 5

    stage_accounts([row("001A", 0)], polls_before_complete: :never)
    assert {:error, :job_timeout} = fetch(stream([]), nil, max_polls: 3)
  end

  test "a query of any other shape is refused" do
    StrictTransport.stage(%{})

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
