# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ast-forks/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Adapters.SalesforceBulk20 do
  @moduledoc """
  The Salesforce Bulk API 2.0 adapter (§7) — the first real vertical.

  Bulk 2.0 gives **state snapshots cursorable by `SystemModstamp`, not an
  event feed**: each sync runs one query job over
  `WHERE <cursor condition> ORDER BY SystemModstamp, Id`, downloads the
  results, and the RAW LAYER's periods become the version transitions —
  the discrete events are derived by mapping, never invented here.

  ## The query

  The stream's `select` is the SOQL declaration (it carries no WHERE of
  its own). The adapter appends, each condition in parentheses and
  joined by `AND`:

    * the stream's static `where`, when declared, verbatim — trusted
      source code from the DSL, never user input;
    * the cursor condition, once there is a cursor.

  Datetime cursor values are written as unquoted ISO 8601 literals in
  UTC with millisecond precision (`SystemModstamp > 2026-01-04T11:31:15.000Z`):
  SOQL refuses a quoted datetime. A cursor value that is not a datetime
  is written as a quoted, escaped string literal.

  ## The cursor never cuts a tie

  Many rows can share one `SystemModstamp` (a bulk update stamps them
  all alike). A batch cut by `:limit` resumes with a keyset cursor, the
  last landed row's `SystemModstamp` AND `Id`:

      SystemModstamp > T OR (SystemModstamp = T AND Id > 'last id')

  ordered by `SystemModstamp, Id`, so the rest of a tie, however large,
  comes in the next batch. A batch that is not cut landed every row up
  to its largest `SystemModstamp`, so its cursor is that value alone,
  strictly greater from then on. Every row lands exactly once across
  resumed batches and runs. Every row must therefore carry `Id` and
  `SystemModstamp`; a batch without them is refused before it lands.

  ## Result sets

  Results are RFC 4180 CSV, parsed by
  `AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV`: quoted
  fields may hold commas, doubled quotes and line breaks.

  ## Deleted and archived rows

  A plain `query` returns neither deleted rows nor archived activity
  records (a plain query of archived Tasks misses almost all of them). A
  stream declared `query_all true` runs its job as Bulk 2.0 `queryAll`
  instead; the default stays `query`.

  A row the source reports as deleted is a row like any other: it lands
  through `land` as a NEW VERSION of its source record (a deleted row's
  `SystemModstamp` moves, so the cursor passes it and its payload
  differs), with the source's own flag on the version — `"IsDeleted"` is
  `"true"` in the raw payload, exactly as the source sent it. Nothing is
  hard-deleted and no tombstone is invented: the prior versions stay
  readable as-of, and what a deletion MEANS (retract a statement, retire
  a golden record) is the mapping's business.

  Because the flag is the only signal, a `query_all` stream whose
  `select` omits `IsDeleted` is refused at the first sync, never landed:
  a deleted row that looks live is worse than no deleted rows.

  ## Budget as data (§7)

  Every transport call is accounted against the source's `rate_budget`
  (e.g. `[daily: 250_000]`, the org's daily API budget). Exhaustion
  raises `AshDiscreteBusinessEvents.Adapters.BudgetExhausted` — the job
  FAILs visibly, lineage records it, and the feed PAUSES (the cursor
  stands where the last completed batch ended); it does not degrade by
  silently skipping or truncating.

  ## PK-chunking awareness

  Large result sets come back as multiple result sets (PK chunks). The
  download fetches every chunk — each an accounted API call — so a
  chunked job costs more budget than a plain one and the accounting is
  honest about it.

  ## The auth edge (ADR 0011)

  The adapter never fetches tokens. `conn` — the transport's connection
  (`%{instance_url:, token:}`) — arrives from the configured
  `AshDiscreteBusinessEvents.Adapters.AuthProvider` via the sync runner.
  A connection id is never an action argument; a test double stands in
  for Nango in CI (no live Nango dependency).
  """

  @behaviour AshDiscreteBusinessEvents.Adapters.Adapter

  alias AshDiscreteBusinessEvents.Adapters.BudgetExhausted

  @cursor_field "SystemModstamp"
  @id_field "Id"
  @deleted_field "IsDeleted"
  @calls_per_batch 3
  @poll_attempts 120

  @doc """
  The transport for this adapter — the `:salesforce_bulk20_transport`
  application env, defaulting to the Req wiring (live-shaped, CI uses
  the fixture-corpus transport).
  """
  @spec transport() :: module()
  def transport do
    Application.get_env(
      :ash_discrete_business_events,
      :salesforce_bulk20_transport,
      AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.ReqTransport
    )
  end

  @impl true
  def cursor_field(_stream), do: @cursor_field

  @impl true
  def api_calls_per_batch, do: @calls_per_batch

  @impl true
  def fetch_batch(source, stream, conn, cursor, opts) do
    transport = Keyword.get(opts, :transport, transport())
    calls_used = Keyword.get(opts, :api_calls_used, 0)
    limit = Keyword.get(opts, :limit)
    budget = budget(source)

    soql = soql(stream, cursor, limit)
    opts = Keyword.put(opts, :operation, operation(stream))

    # Two certain spends per batch: the job create and the results
    # download (PK-chunked downloads spend extra retrieves — accounted).
    with :ok <- budget_check(budget, calls_used, 1),
         {:ok, job_id} <- transport.create_query_job(conn, soql, opts),
         :ok <- poll_until_complete(transport, conn, job_id, opts),
         :ok <- budget_check(budget, calls_used, 2),
         {:ok, %{records: records, pk_chunked?: chunked?}} <-
           transport.download_results(conn, job_id, opts),
         records = maybe_limit(records, limit),
         :ok <- check_cursor_fields(stream, records),
         :ok <- check_deletion_flag(stream, records) do
      complete? = complete?(records, limit)
      next_cursor = next_cursor(records, cursor, complete?)

      {:ok,
       %{
         records: records,
         next_cursor: next_cursor,
         complete?: complete?,
         pk_chunked?: chunked?,
         api_calls_used: calls_used + calls_spent(chunked?)
       }}
    end
  end

  # The Bulk 2.0 job operation for the stream — `queryAll` also returns
  # deleted and archived rows. The transport receives it as the
  # `:operation` option (`:query` | `:query_all`).
  defp operation(%{query_all: true}), do: :query_all
  defp operation(_stream), do: :query

  defp check_deletion_flag(%{query_all: true} = stream, records) do
    case Enum.find(records, &(not Map.has_key?(&1, @deleted_field))) do
      nil ->
        :ok

      row ->
        {:error,
         "stream #{inspect(stream.name)} runs as queryAll but its rows carry no " <>
           "`#{@deleted_field}` (row #{inspect(Map.get(row, "Id"))}): a deleted row would land " <>
           "looking live. Add `#{@deleted_field}` to the stream's `select`."}
    end
  end

  defp check_deletion_flag(_stream, _records), do: :ok

  # The cursor is computed from every row's SystemModstamp and Id: a row
  # without them could never be resumed past honestly.
  defp check_cursor_fields(stream, records) do
    case Enum.find(records, &(blank?(&1[@cursor_field]) or blank?(&1[@id_field]))) do
      nil ->
        :ok

      _row ->
        {:error,
         "stream #{inspect(stream.name)} returned a row without `#{@id_field}` or " <>
           "`#{@cursor_field}`: the cursor cannot resume past it. Select both in the " <>
           "stream's `select`."}
    end
  end

  defp blank?(value), do: value in [nil, ""]

  # The stream's `select` is the SOQL declaration (it carries no WHERE of
  # its own); the static `where` and the cursor condition are appended,
  # each in parentheses.
  defp soql(stream, cursor, limit) do
    select = String.trim(stream.select || "")

    where =
      case Enum.reject([static_condition(stream), cursor_condition(cursor)], &is_nil/1) do
        [] -> ""
        conditions -> " WHERE " <> Enum.map_join(conditions, " AND ", &"(#{&1})")
      end

    base = "#{select}#{where} ORDER BY #{@cursor_field}, #{@id_field}"

    case limit do
      nil -> base
      n -> "#{base} LIMIT #{n}"
    end
  end

  defp static_condition(%{where: where}) when is_binary(where) do
    case String.trim(where) do
      "" -> nil
      condition -> condition
    end
  end

  defp static_condition(_stream), do: nil

  # `{T}` resumes strictly after T; `{T, id}` (a batch cut by the limit)
  # resumes after the last landed row of T's tie.
  defp cursor_condition(cursor) when is_map(cursor) do
    case {Map.get(cursor, @cursor_field), Map.get(cursor, @id_field)} do
      {nil, _id} ->
        nil

      {value, nil} ->
        "#{@cursor_field} > #{cursor_literal(value)}"

      {value, id} ->
        literal = cursor_literal(value)

        "#{@cursor_field} > #{literal} OR " <>
          "(#{@cursor_field} = #{literal} AND #{@id_field} > #{string_literal(id)})"
    end
  end

  defp cursor_condition(_cursor), do: nil

  # SOQL datetime literals are unquoted ISO 8601; Salesforce stamps carry
  # milliseconds, so the literal is the UTC instant at millisecond
  # precision (equal to the stamp the row carried). Anything that is not
  # a datetime is a quoted string literal.
  defp cursor_literal(%DateTime{} = dt), do: datetime_literal(dt)

  defp cursor_literal(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> datetime_literal(dt)
      {:error, _reason} -> string_literal(value)
    end
  end

  defp cursor_literal(value) when is_number(value), do: to_string(value)
  defp cursor_literal(value), do: string_literal(to_string(value))

  defp datetime_literal(dt) do
    {microsecond, _precision} = dt.microsecond
    millisecond = div(microsecond, 1000) * 1000

    dt
    |> DateTime.shift_zone!("Etc/UTC")
    |> Map.put(:microsecond, {millisecond, 3})
    |> DateTime.to_iso8601()
  end

  # SOQL string literals: single-quoted, backslash escapes.
  defp string_literal(value) do
    escaped =
      String.replace(value, ["\\", "'", "\"", "\n", "\r", "\t"], fn
        "\\" -> "\\\\"
        "'" -> "\\'"
        "\"" -> "\\\""
        "\n" -> "\\n"
        "\r" -> "\\r"
        "\t" -> "\\t"
      end)

    "'" <> escaped <> "'"
  end

  defp poll_until_complete(transport, conn, job_id, opts) do
    # Polls are capped by attempts, not budgeted individually: the two
    # certain spends (create + download) are the budgeted units.
    Enum.reduce_while(1..@poll_attempts, :ok, fn _attempt, :ok ->
      case transport.job_state(conn, job_id, opts) do
        {:ok, :completed} -> {:halt, :ok}
        {:ok, :in_progress} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # PK-chunked downloads spend extra retrieve calls — accounted.
  defp calls_spent(true), do: 4
  defp calls_spent(false), do: 2

  defp budget(source) do
    case source.rate_budget[:daily] do
      nil -> nil
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp budget_check(nil, _calls_used, _pending), do: :ok

  defp budget_check(budget, calls_used, pending) do
    if calls_used + pending > budget do
      {:error,
       BudgetExhausted.exception(
         message:
           "rate_budget exhausted: #{calls_used} call(s) spent, #{pending} more needed, " <>
             "daily budget #{budget} — the feed pauses; the next sync resumes from the cursor",
         calls_used: calls_used
       )}
    else
      :ok
    end
  end

  defp maybe_limit(records, nil), do: records
  defp maybe_limit(records, limit), do: Enum.take(records, limit)

  # A complete batch landed every row up to its largest SystemModstamp:
  # resume STRICTLY AFTER it (an equal-timestamp boundary must not re-land
  # forever). Records carry ISO strings from the API; the comparison is
  # on the parsed instant when both sides parse, falling back to the
  # string ordering.
  #
  # A batch cut by the limit may have cut a tie: resume after its LAST
  # row, in the query's `SystemModstamp, Id` order, keyed on both.
  defp next_cursor([], cursor, _complete?), do: cursor || %{}

  defp next_cursor(records, _cursor, false = _complete?) do
    last = List.last(records)
    %{@cursor_field => Map.fetch!(last, @cursor_field), @id_field => Map.fetch!(last, @id_field)}
  end

  defp next_cursor(records, _cursor, true = _complete?) do
    max_value =
      records
      |> Enum.map(&Map.get(&1, @cursor_field))
      |> Enum.max(&cursor_compare/2)

    %{@cursor_field => max_value}
  end

  defp complete?(records, limit) when is_integer(limit), do: length(records) < limit
  defp complete?(_records, _limit), do: true

  defp cursor_compare(a, b) do
    case {parse_dt(a), parse_dt(b)} do
      {{:ok, da}, {:ok, db}} -> DateTime.compare(da, db) == :gt
      _ -> to_string(a) > to_string(b)
    end
  end

  defp parse_dt(value) when is_binary(value) do
    case DateTime.from_iso8601(String.replace_suffix(value, "+0000", "Z")) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_dt(%DateTime{} = dt), do: {:ok, dt}
  defp parse_dt(_), do: :error
end
