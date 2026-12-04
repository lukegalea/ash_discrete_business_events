# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport do
  @moduledoc """
  A strict Bulk 2.0 fixture transport for tests: it answers the SOQL the
  adapter writes the way an org would, against rows the test staged.
  Hosts and connector packages test their streams against it instead of
  writing their own double.

      alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport

      StrictTransport.stage(
        [
          %{"Id" => "001A", "Name" => "Acme", "StageName" => "Closed Won",
            "SystemModstamp" => "2026-03-01T09:00:00.000Z"}
        ],
        page_size: 100
      )

      {:ok, summary} =
        AshDiscreteBusinessEvents.Adapters.Sync.run(
          source: source,
          stream: stream,
          source_record: MyApp.SourceRecord,
          cursor: nil,
          transport: StrictTransport,
          auth_provider: MyApp.TestAuth
        )

  It is a test helper: state lives in the CALLING process's dictionary
  (a sync runs in the caller's process), so concurrent tests never see
  each other's rows. `stage/2` before syncing.

  ## What it honours

    * **The query's shape.** `SELECT <fields> FROM <object> [WHERE
      (<condition>) AND …] ORDER BY SystemModstamp, Id [LIMIT n]`, the
      shape the adapter writes. Anything else is refused with
      `{:error, {:malformed_query, detail}}`.
    * **The cursor.** `SystemModstamp > T` and the keyset form
      `SystemModstamp > T OR (SystemModstamp = T AND Id > 'id')`. Datetime
      literals must be unquoted ISO 8601 (SOQL refuses a quoted datetime,
      and so does this transport).
    * **`WHERE`.** A condition is the cursor condition, a condition the
      test registered with a predicate (`:conditions`, matched by its exact
      text), or a simple comparison the transport evaluates itself:
      `Field = value` or `Field != value` with a quoted string, `true`,
      `false`, `null` or a number, joined by `AND` or `OR` (no nested
      parentheses, no mixing `AND` and `OR` in one condition). A condition
      it cannot read is refused, never ignored.
    * **`query` versus `queryAll`.** The adapter passes the job operation
      as the `:operation` option. A plain `query` does not return rows
      whose `IsDeleted` or `IsArchived` is `"true"`; `queryAll` does.
    * **Merged rows.** Salesforce deletes the losing record of a merge and
      names the survivor in `MasterRecordId`: stage such a row as
      `%{"IsDeleted" => "true", "MasterRecordId" => "<survivor id>"}` (a
      live row has `"MasterRecordId"` empty or absent). Like any deleted
      row it is hidden from a plain `query`, returned by `queryAll`, and
      served with `MasterRecordId` when the stream's `select` names it.
    * **Order, `LIMIT` and field projection.** Rows are filtered, ordered
      by `SystemModstamp, Id`, cut at the `LIMIT` and projected onto the
      selected fields (a field a row lacks is empty, as Salesforce writes
      a null).
    * **Result CSV and paging.** Results are written as Bulk 2.0 writes
      them, a header and every field quoted, split into pages of
      `:page_size` rows (a job with more than one page reports
      `pk_chunked?: true`), and each page is read back in
      `:chunk_bytes`-sized chunks through the package's CSV parser.
    * **Job state.** `:polls_before_complete` polls answer `:in_progress`
      before the job completes (`:never` keeps it in progress forever).

  Every download sends `{:strict_bulk20, soql, served_ids}` to the
  calling process, so a test can assert what each batch served.
  """

  @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV

  @query ~r/\ASELECT (?<fields>[A-Za-z0-9_]+(?:, [A-Za-z0-9_]+)*) FROM (?<object>[A-Za-z0-9_]+)(?: WHERE (?<where>.+?))? ORDER BY SystemModstamp, Id(?: LIMIT (?<limit>[1-9][0-9]*))?\z/s
  @after_stamp ~r/\ASystemModstamp > (?<t>\S+)\z/
  @after_tie ~r/\ASystemModstamp > (?<t>\S+) OR \(SystemModstamp = (?<t2>\S+) AND Id > '(?<id>[A-Za-z0-9]+)'\)\z/
  @datetime ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?(Z|[+-]\d{2}:?\d{2})\z/
  @comparison ~r/\A(?<field>[A-Za-z_][A-Za-z0-9_]*) (?<op>=|!=) (?<value>'(?:[^'\\]|\\.)*'|true|false|null|-?\d+(?:\.\d+)?)\z/
  @hidden_flags ["IsDeleted", "IsArchived"]

  @typedoc "A staged row: field name to the string value the API would send."
  @type row :: %{optional(String.t()) => String.t()}

  @doc """
  Stages `rows` for the calling process (replacing any staged before).

  Options:

    * `:conditions` — `%{"<static where>" => (row -> boolean)}`, the
      conditions the transport accepts besides the cursor condition and
      the comparisons it evaluates itself. Matched by exact text.
    * `:page_size` — rows per result page (default: one page).
    * `:chunk_bytes` — the size of the chunks each page is parsed in
      (default 7: small, so chunk boundaries fall inside fields).
    * `:line_ending` — `"\\n"` (default) or `"\\r\\n"`.
    * `:polls_before_complete` — how many polls of each job answer
      `:in_progress` first (default 0); `:never` never completes.
  """
  @spec stage([row()], keyword()) :: :ok
  def stage(rows, opts \\ []) when is_list(rows) do
    Process.put(__MODULE__, %{
      rows: rows,
      conditions: Keyword.get(opts, :conditions, %{}),
      page_size: Keyword.get(opts, :page_size),
      chunk_bytes: Keyword.get(opts, :chunk_bytes, 7),
      line_ending: Keyword.get(opts, :line_ending, "\n"),
      polls_before_complete: Keyword.get(opts, :polls_before_complete, 0)
    })

    :ok
  end

  @doc "Writes `rows` as Bulk 2.0 result CSV: a header, every field quoted."
  @spec encode([row()], [String.t()], String.t()) :: String.t()
  def encode(rows, fields, line_ending \\ "\n") do
    lines = [fields | Enum.map(rows, fn row -> Enum.map(fields, &field_value(row, &1)) end)]

    Enum.map_join(lines, "", fn values ->
      Enum.map_join(values, ",", &("\"" <> String.replace(&1, "\"", "\"\"") <> "\"")) <>
        line_ending
    end)
  end

  defp field_value(row, field) do
    case Map.get(row, field) do
      nil -> ""
      value -> to_string(value)
    end
  end

  @impl true
  def create_query_job(_conn, soql, opts) do
    config = config!()
    operation = Keyword.get(opts, :operation, :query)

    with {:ok, query} <- parse(soql, config) do
      rows =
        config.rows
        |> Enum.filter(&(visible?(&1, operation) and query.where.(&1)))
        |> Enum.sort_by(&{DateTime.to_unix(stamp!(&1["SystemModstamp"]), :microsecond), &1["Id"]})
        |> take(query.limit)

      pages =
        rows
        |> paginate(config.page_size)
        |> Enum.map(&encode(&1, query.fields, config.line_ending))

      job_id = "750" <> Integer.to_string(System.unique_integer([:positive]))

      Process.put({__MODULE__, job_id}, %{
        soql: soql,
        pages: pages,
        polls_left: config.polls_before_complete
      })

      {:ok, job_id}
    end
  end

  @impl true
  def job_state(_conn, job_id, _opts) do
    case Process.get({__MODULE__, job_id}) do
      nil ->
        {:error, {:unknown_job, job_id}}

      %{polls_left: :never} ->
        {:ok, :in_progress}

      %{polls_left: 0} ->
        {:ok, :completed}

      %{polls_left: n} = job ->
        Process.put({__MODULE__, job_id}, %{job | polls_left: n - 1})
        {:ok, :in_progress}
    end
  end

  @impl true
  def download_results(_conn, job_id, _opts) do
    %{soql: soql, pages: pages} = Process.get({__MODULE__, job_id})
    %{chunk_bytes: size} = config!()

    pages
    |> Enum.reduce_while({:ok, []}, fn page, {:ok, acc} ->
      case page |> chunks(size) |> CSV.parse_chunks() do
        {:ok, rows} -> {:cont, {:ok, acc ++ rows}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} ->
        send(self(), {:strict_bulk20, soql, Enum.map(rows, & &1["Id"])})
        {:ok, %{records: rows, pk_chunked?: length(pages) > 1}}

      error ->
        error
    end
  end

  defp config! do
    Process.get(__MODULE__) || raise "#{inspect(__MODULE__)}: stage/2 the rows first"
  end

  # A plain query hides what the source reports as deleted or archived.
  defp visible?(_row, :query_all), do: true
  defp visible?(row, _query), do: not Enum.any?(@hidden_flags, &(Map.get(row, &1) == "true"))

  defp paginate([], _size), do: [[]]
  defp paginate(rows, nil), do: [rows]
  defp paginate(rows, size) when is_integer(size) and size > 0, do: Enum.chunk_every(rows, size)

  defp chunks(<<>>, _size), do: []
  defp chunks(bin, size) when byte_size(bin) <= size, do: [bin]

  defp chunks(bin, size) do
    <<chunk::binary-size(^size), rest::binary>> = bin
    [chunk | chunks(rest, size)]
  end

  defp take(rows, nil), do: rows
  defp take(rows, limit), do: Enum.take(rows, limit)

  # ── the query ─────────────────────────────────────────────────────────

  defp parse(soql, config) do
    with %{"fields" => fields, "where" => where, "limit" => limit} <-
           Regex.named_captures(@query, soql) || {:error, {:malformed_query, soql}},
         {:ok, conditions} <- split_conditions(where),
         {:ok, predicates} <- predicates(conditions, config) do
      {:ok,
       %{
         fields: String.split(fields, ", "),
         where: fn row -> Enum.all?(predicates, & &1.(row)) end,
         limit: if(limit == "", do: nil, else: String.to_integer(limit))
       }}
    end
  end

  # `(a) AND (b) AND …` — each condition parenthesised, quotes respected.
  defp split_conditions(""), do: {:ok, []}

  defp split_conditions("(" <> rest) do
    with {:ok, condition, rest} <- group(rest, 0, false, ""),
         {:ok, more} <- after_group(rest) do
      {:ok, [condition | more]}
    end
  end

  defp split_conditions(where), do: {:error, {:malformed_query, "unparenthesised: " <> where}}

  defp after_group(""), do: {:ok, []}
  defp after_group(" AND " <> rest), do: split_conditions(rest)
  defp after_group(rest), do: {:error, {:malformed_query, "after a condition: " <> rest}}

  defp group(<<?\\, c, rest::binary>>, depth, true, acc),
    do: group(rest, depth, true, acc <> <<?\\, c>>)

  defp group(<<?', rest::binary>>, depth, quoted?, acc),
    do: group(rest, depth, not quoted?, acc <> "'")

  defp group(<<?(, rest::binary>>, depth, false, acc),
    do: group(rest, depth + 1, false, acc <> "(")

  defp group(<<?), rest::binary>>, 0, false, acc), do: {:ok, acc, rest}

  defp group(<<?), rest::binary>>, depth, false, acc),
    do: group(rest, depth - 1, false, acc <> ")")

  defp group(<<c, rest::binary>>, depth, quoted?, acc),
    do: group(rest, depth, quoted?, acc <> <<c>>)

  defp group(<<>>, _depth, _quoted?, acc), do: {:error, {:malformed_query, "unbalanced: " <> acc}}

  defp predicates(conditions, config) do
    Enum.reduce_while(conditions, {:ok, []}, fn condition, {:ok, acc} ->
      case predicate(condition, config) do
        {:ok, predicate} -> {:cont, {:ok, acc ++ [predicate]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp predicate(condition, config) do
    cond do
      captures = Regex.named_captures(@after_tie, condition) ->
        after_tie(condition, captures)

      captures = Regex.named_captures(@after_stamp, condition) ->
        with {:ok, t} <- datetime(captures["t"]) do
          {:ok, fn row -> DateTime.compare(stamp!(row["SystemModstamp"]), t) == :gt end}
        end

      predicate = Map.get(config.conditions, condition) ->
        {:ok, predicate}

      true ->
        comparisons(condition)
    end
  end

  defp after_tie(condition, captures) do
    with {:ok, t} <- datetime(captures["t"]),
         {:ok, ^t} <- datetime(captures["t2"]) do
      id = captures["id"]

      {:ok,
       fn row ->
         case DateTime.compare(stamp!(row["SystemModstamp"]), t) do
           :gt -> true
           :eq -> row["Id"] > id
           :lt -> false
         end
       end}
    else
      {:ok, _other} -> {:error, {:malformed_query, "tie bounds differ: " <> condition}}
      error -> error
    end
  end

  # `a = 'x' OR b != 'y'` / `a = 'x' AND b = true` — one connective per
  # condition, split outside quotes.
  defp comparisons(condition) do
    ors = split_outside_quotes(condition, " OR ")
    ands = split_outside_quotes(condition, " AND ")

    cond do
      length(ors) > 1 and length(ands) > 1 ->
        {:error, {:malformed_query, "AND and OR mixed in one condition: " <> condition}}

      length(ors) > 1 ->
        with {:ok, tests} <- each_comparison(ors, condition),
             do: {:ok, fn row -> Enum.any?(tests, & &1.(row)) end}

      true ->
        with {:ok, tests} <- each_comparison(ands, condition),
             do: {:ok, fn row -> Enum.all?(tests, & &1.(row)) end}
    end
  end

  defp each_comparison(parts, condition) do
    Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
      case Regex.named_captures(@comparison, part) do
        %{"field" => field, "op" => op, "value" => value} ->
          {:cont, {:ok, acc ++ [comparison(field, op, literal(value))]}}

        nil ->
          {:halt, {:error, {:malformed_query, "unknown condition: " <> condition}}}
      end
    end)
  end

  defp comparison(field, "=", expected), do: &(row_value(&1, field) == expected)
  defp comparison(field, "!=", expected), do: &(row_value(&1, field) != expected)

  # A staged row holds strings, as the API sends them; an absent or empty
  # field is SOQL's null.
  defp row_value(row, field) do
    case Map.get(row, field) do
      nil -> nil
      "" -> nil
      value -> to_string(value)
    end
  end

  defp literal("null"), do: nil
  defp literal("true"), do: "true"
  defp literal("false"), do: "false"

  defp literal("'" <> quoted) do
    quoted
    |> String.slice(0..-2//1)
    |> String.replace(~r/\\(.)/, "\\1")
  end

  defp literal(number), do: number

  defp split_outside_quotes(text, separator), do: split_outside(text, separator, false, "", [])

  defp split_outside(<<>>, _sep, _quoted?, current, acc), do: Enum.reverse([current | acc])

  defp split_outside(<<?\\, c, rest::binary>>, sep, true, current, acc),
    do: split_outside(rest, sep, true, current <> <<?\\, c>>, acc)

  defp split_outside(<<?', rest::binary>>, sep, quoted?, current, acc),
    do: split_outside(rest, sep, not quoted?, current <> "'", acc)

  defp split_outside(text, sep, false, current, acc) do
    if String.starts_with?(text, sep) do
      rest = binary_part(text, byte_size(sep), byte_size(text) - byte_size(sep))
      split_outside(rest, sep, false, "", [current | acc])
    else
      <<c, rest::binary>> = text
      split_outside(rest, sep, false, current <> <<c>>, acc)
    end
  end

  defp split_outside(<<c, rest::binary>>, sep, true, current, acc),
    do: split_outside(rest, sep, true, current <> <<c>>, acc)

  defp datetime("'" <> _ = literal) do
    {:error,
     {:malformed_query,
      "value of filter criterion for field 'SystemModstamp' must be of type dateTime and " <>
        "should not be enclosed in quotes: " <> literal}}
  end

  defp datetime(literal) do
    with true <- Regex.match?(@datetime, literal),
         {:ok, dt} <- parse_datetime(literal) do
      {:ok, dt}
    else
      _ -> {:error, {:malformed_query, "not a datetime literal: " <> literal}}
    end
  end

  defp stamp!(value) do
    case parse_datetime(value) do
      {:ok, dt} -> dt
      :error -> raise ArgumentError, "staged row's SystemModstamp is not a datetime"
    end
  end

  # The API writes `+0000`; ISO 8601's extended form is `+00:00`.
  defp parse_datetime(value) when is_binary(value) do
    value = Regex.replace(~r/([+-]\d{2})(\d{2})\z/, value, "\\1:\\2")

    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, dt}
      {:error, _} -> :error
    end
  end

  defp parse_datetime(_value), do: :error
end
