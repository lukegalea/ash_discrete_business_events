# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.StrictBulk20 do
  @moduledoc """
  A strict Bulk 2.0 fixture transport: it answers the SOQL the adapter
  writes the way an org would, against rows the test staged.

    * The query must have the adapter's shape: `SELECT <fields> FROM
      <object> [WHERE (<condition>) AND …] ORDER BY SystemModstamp, Id
      [LIMIT n]`. Anything else is refused.
    * A condition is either the cursor condition, whose datetime literals
      must be unquoted ISO 8601 (SOQL refuses a quoted datetime), or one
      of the static conditions the test registered with a predicate.
    * Rows are filtered, ordered by `SystemModstamp, Id`, cut at the
      LIMIT, projected onto the selected fields and written as CSV with
      every field quoted (as Bulk 2.0 writes results), then read back in
      `chunk_bytes`-sized chunks through the package's CSV parser.

  State lives in the calling process (a sync runs in the test's own
  process): `stage/2` before syncing. Every download sends
  `{:strict_bulk20, soql, served_ids}` to the caller.
  """

  @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV

  @query ~r/\ASELECT (?<fields>[A-Za-z0-9_]+(?:, [A-Za-z0-9_]+)*) FROM (?<object>[A-Za-z0-9_]+)(?: WHERE (?<where>.+?))? ORDER BY SystemModstamp, Id(?: LIMIT (?<limit>[1-9][0-9]*))?\z/s
  @after_stamp ~r/\ASystemModstamp > (?<t>\S+)\z/
  @after_tie ~r/\ASystemModstamp > (?<t>\S+) OR \(SystemModstamp = (?<t2>\S+) AND Id > '(?<id>[A-Za-z0-9]+)'\)\z/
  @datetime ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?(Z|[+-]\d{2}:\d{2})\z/

  @doc """
  Stages `rows` (maps of field name to string value) for this process.

    * `:conditions` — `%{"<static where>" => predicate}` the transport
      accepts besides the cursor condition.
    * `:chunk_bytes` — the download's chunk size (default 7).
    * `:line_ending` — `"\\n"` (default) or `"\\r\\n"`.
  """
  def stage(rows, opts \\ []) do
    Process.put(__MODULE__, %{
      rows: rows,
      conditions: Keyword.get(opts, :conditions, %{}),
      chunk_bytes: Keyword.get(opts, :chunk_bytes, 7),
      line_ending: Keyword.get(opts, :line_ending, "\n")
    })
  end

  @doc "Writes `rows` as Bulk 2.0 result CSV: a header, every field quoted."
  def encode(rows, fields, line_ending \\ "\n") do
    lines = [fields | Enum.map(rows, fn row -> Enum.map(fields, &Map.get(row, &1, "")) end)]

    Enum.map_join(lines, "", fn values ->
      Enum.map_join(values, ",", &("\"" <> String.replace(&1, "\"", "\"\"") <> "\"")) <>
        line_ending
    end)
  end

  @impl true
  def create_query_job(_conn, soql, _opts) do
    config = Process.get(__MODULE__) || raise "StrictBulk20.stage/2 the rows first"

    with {:ok, query} <- parse(soql, config) do
      rows =
        config.rows
        |> Enum.filter(query.where)
        |> Enum.sort_by(&{DateTime.to_unix(stamp(&1["SystemModstamp"]), :microsecond), &1["Id"]})
        |> take(query.limit)

      job_id = "750" <> Integer.to_string(System.unique_integer([:positive]))
      Process.put({__MODULE__, job_id}, {soql, encode(rows, query.fields, config.line_ending)})
      {:ok, job_id}
    end
  end

  @impl true
  def job_state(_conn, _job_id, _opts), do: {:ok, :completed}

  @impl true
  def download_results(_conn, job_id, _opts) do
    {soql, csv} = Process.get({__MODULE__, job_id})
    %{chunk_bytes: size} = Process.get(__MODULE__)

    with {:ok, rows} <- csv |> chunks(size) |> CSV.parse_chunks() do
      send(self(), {:strict_bulk20, soql, Enum.map(rows, & &1["Id"])})
      {:ok, %{records: rows, pk_chunked?: false}}
    end
  end

  defp chunks(<<>>, _size), do: []

  defp chunks(bin, size) when byte_size(bin) <= size, do: [bin]

  defp chunks(bin, size) do
    <<chunk::binary-size(^size), rest::binary>> = bin
    [chunk | chunks(rest, size)]
  end

  defp take(rows, nil), do: rows
  defp take(rows, limit), do: Enum.take(rows, limit)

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
        with {:ok, t} <- datetime(captures["t"]),
             {:ok, ^t} <- datetime(captures["t2"]) do
          id = captures["id"]

          {:ok,
           fn row ->
             case DateTime.compare(stamp(row["SystemModstamp"]), t) do
               :gt -> true
               :eq -> row["Id"] > id
               :lt -> false
             end
           end}
        else
          {:ok, _other} -> {:error, {:malformed_query, "tie bounds differ: " <> condition}}
          error -> error
        end

      captures = Regex.named_captures(@after_stamp, condition) ->
        with {:ok, t} <- datetime(captures["t"]) do
          {:ok, fn row -> DateTime.compare(stamp(row["SystemModstamp"]), t) == :gt end}
        end

      predicate = Map.get(config.conditions, condition) ->
        {:ok, predicate}

      true ->
        {:error, {:malformed_query, "unknown condition: " <> condition}}
    end
  end

  defp datetime("'" <> _ = literal) do
    {:error,
     {:malformed_query,
      "value of filter criterion for field 'SystemModstamp' must be of type dateTime and " <>
        "should not be enclosed in quotes: " <> literal}}
  end

  defp datetime(literal) do
    with true <- Regex.match?(@datetime, literal),
         {:ok, dt, _offset} <- DateTime.from_iso8601(literal) do
      {:ok, dt}
    else
      _ -> {:error, {:malformed_query, "not a datetime literal: " <> literal}}
    end
  end

  defp stamp(value) do
    {:ok, dt, _offset} = DateTime.from_iso8601(value)
    dt
  end
end
