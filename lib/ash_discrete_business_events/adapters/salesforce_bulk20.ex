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
    * the stream's `initial_window`, when declared, during the first
      sync only (below) — verbatim, trusted like `where`;
    * the cursor condition, once there is a cursor.

  Datetime cursor values are written as unquoted ISO 8601 literals in
  UTC with millisecond precision (`SystemModstamp > 2026-01-04T11:31:15.000Z`):
  SOQL refuses a quoted datetime. A cursor value that is not a datetime
  is written as a quoted, escaped string literal.

  ## The first sync's window

  A stream's `initial_window` (say `"CreatedDate = LAST_N_DAYS:730"`)
  bounds the backfill: it is ANDed into the query while the stream has
  no cursor position (a `nil` cursor, or one without `SystemModstamp`).
  A batch of that backfill cut by `:limit` resumes by keyset, as any
  cut batch does, with `"initial_window" => true` in its cursor, so the
  rest of the backfill (the next batch, or the next run when the run
  stopped there) stays windowed. The first batch that catches up drops
  it, and always returns a position: when the window matched nothing,
  `%{"SystemModstamp" => <the query's start, less lookback_seconds>}`.
  From then on the query is the cursor condition alone, and a record the
  window left out lands as soon as it changes. Persist the cursor as
  returned.

  A re-sync from a `nil` cursor is windowed again, so it does not see
  records outside the window: one that had already landed and was
  deleted since (or changed while the stream was not syncing) keeps its
  last landed version. A repair re-sync that must see every record
  passes `initial_window: false` (`Adapters.Sync.run/1` hands it to
  `fetch_batch/5`): the window is not applied, and the cursor it
  returns is never marked.

  A permanent `where` relative to the clock is no substitute: it slides
  with every run, so a record that ages out of it is never read again
  (its later edits never land), and what a stream holds depends on when
  each run happened rather than on the source's history.

  ## The cursor reaches back

  A query job sees a snapshot. A row committed after it, with a
  `SystemModstamp` at or below the largest stamp the job returned, would
  be skipped forever by a cursor strictly after that stamp. So a batch
  that caught up resumes from its largest stamp LESS the stream's
  `lookback_seconds` (default 300): the next run re-reads that window.
  The overlap writes nothing (landing an identical observation is a
  no-op) and the late row lands. The cursor never moves back past the
  one the batch started from. A `lookback_seconds` of `0` resumes
  strictly after the largest stamp; a cursor value that is not a
  datetime is never shifted.

  ## The cursor never cuts a tie

  Many rows can share one `SystemModstamp` (a bulk update stamps them
  all alike). A batch cut by `:limit` resumes with a keyset cursor, the
  last landed row's `SystemModstamp` AND `Id`:

      SystemModstamp > T OR (SystemModstamp = T AND Id > 'last id')

  ordered by `SystemModstamp, Id`, so the rest of a tie, however large,
  comes in the next batch. A batch that is not cut landed every row up
  to its largest `SystemModstamp`, so its cursor is that value alone
  (less the lookback, above). An EMPTY batch that follows a batch the
  limit cut (the last full batch held exactly `limit` rows) has caught
  up as well: it resumes from the keyset cursor's stamp less the
  lookback, never from the keyset cursor itself, so a late row at or
  before that stamp is still read. Every row lands at least once across
  resumed batches and runs, and an unchanged row lands only once. Every
  row must therefore carry `Id` and
  `SystemModstamp`; a batch without them is refused before it lands.

  ## Result sets

  Results are RFC 4180 CSV, parsed by
  `AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV`: quoted
  fields may hold commas, doubled quotes and line breaks.

  ## Deleted and archived rows

  A plain `query` returns neither deleted rows nor archived activity
  records (a plain query of archived Tasks misses almost all of them). A
  stream declared `query_all true` (or `merges true`, which implies it)
  runs its job as Bulk 2.0 `queryAll` instead; the default stays `query`.

  A row the source reports as deleted is a row like any other: it lands
  through `land` as a NEW VERSION of its source record (a deleted row's
  `SystemModstamp` moves, so the cursor passes it and its payload
  differs), with the source's own flag on the version — `"IsDeleted"` is
  `"true"` in the raw payload, exactly as the source sent it — and the
  standard deletion marker `source_metadata["deleted"] = true` (see
  `deleted?/2` and `Adapters.Sync`). Nothing is hard-deleted and no
  tombstone is invented: the prior versions stay readable as-of, and
  what a deletion MEANS (retract a statement, retire a golden record) is
  the mapping's business.

  Salesforce merges duplicate records: the losing record is deleted and
  its `MasterRecordId` names the survivor. When a deleted row carries a
  non-empty `MasterRecordId` (a stream that wants it adds the field to
  its `select`), its version also carries the standard merge marker
  `source_metadata["merged_into"] = <MasterRecordId>` (see
  `merged_into/2`), so downstream code tells a merge from a plain deletion
  without knowing the field. A deleted row without it, or with it empty,
  is a plain deletion.

  Because the flag is the only signal, a `query_all` stream whose
  `select` omits `IsDeleted` is refused at the first sync, never landed:
  a deleted row that looks live is worse than no deleted rows.

  A merged-away row whose `MasterRecordId` is not selected lands as a
  plain deletion. Whether an object can merge is the host's call, so the
  check is opt-in: a stream declaring `merges true` runs as `queryAll`
  (as if it declared `query_all true`), fails the host's compilation
  when its `select` does not name `MasterRecordId` exactly so cased
  (`stream_problems/1`; `merged_into/2` reads that key), and refuses a
  batch whose rows lack the `MasterRecordId` key before it lands. A
  stream without the flag is not checked.

  ## Polling the job

  The job is polled until it completes, waiting between polls with
  capped exponential backoff: no wait before the first poll, then
  `initial`, `2 × initial`, … up to `max` (`poll_backoff: {1_000,
  30_000}` milliseconds by default). A job still in progress after
  `max_polls` polls (default 120) is `{:error, :job_timeout}`: it is
  never downloaded, never read as done, and the sync fails with
  `AshDiscreteBusinessEvents.Adapters.JobTimeout`. The wait goes through
  `:sleep` (a `(milliseconds -> any)`, default `Process.sleep/1`), so a
  test injects one that returns at once. Pass these through
  `Adapters.Sync.run/1`'s `:adapter_opts`.

  ## Budget as data (§7)

  Every transport call — the job create, EACH poll, and each result
  download — is accounted against the source's `rate_budget`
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
  @merged_field "MasterRecordId"
  @window_marker "initial_window"
  @calls_per_batch 3
  @max_polls 120
  @poll_backoff {1_000, 30_000}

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

  @doc "The adapter applies a stream's `initial_window` (see \"The first sync's window\")."
  @impl true
  def supports_initial_window?, do: true

  @doc """
  Whether the source reports `record` as deleted: its `IsDeleted` is
  `"true"` (any case, as the CSV result carries it) or `true`. The sync
  runner stamps such a version `source_metadata["deleted"] = true`.
  """
  @impl true
  def deleted?(_stream, record), do: deleted_flag?(Map.get(record, @deleted_field))

  defp deleted_flag?(true), do: true

  defp deleted_flag?(value) when is_binary(value),
    do: String.downcase(String.trim(value)) == "true"

  defp deleted_flag?(_value), do: false

  @doc """
  The survivor's id when `record` is a deleted row merged into another:
  its `MasterRecordId`, provided the row is deleted (`deleted?/2`) and
  the field is present and non-empty; `nil` otherwise. The sync runner
  stamps such a version `source_metadata["merged_into"]`.
  """
  @impl true
  def merged_into(stream, record) do
    with true <- deleted?(stream, record),
         survivor when is_binary(survivor) <- Map.get(record, @merged_field),
         survivor when survivor != "" <- String.trim(survivor) do
      survivor
    else
      _ -> nil
    end
  end

  @doc """
  The stream declaration's problems for this adapter: a stream declaring
  `merges true` must select `MasterRecordId`, exactly so cased
  (`merged_into/2` reads that key, and a merged-away row without it
  would land as a plain deletion). Other streams have none.
  """
  @impl true
  def stream_problems(%{merges: true} = stream) do
    if @merged_field in selected_fields(stream.select) do
      []
    else
      [
        "declares `merges true` but its `select` omits `#{@merged_field}` (exactly so " <>
          "cased): a merged-away row would land as a plain deletion. Add " <>
          "`#{@merged_field}` to the `select`."
      ]
    end
  end

  def stream_problems(_stream), do: []

  # The field names of a `SELECT … FROM …`, as written: the result rows
  # are keyed by them, so the match is exact.
  defp selected_fields(select) when is_binary(select) do
    case Regex.run(~r/\A\s*SELECT\s+(.+?)\s+FROM\s/is, select, capture: :all_but_first) do
      [fields] -> fields |> String.split(",") |> Enum.map(&String.trim/1)
      nil -> []
    end
  end

  defp selected_fields(_select), do: []

  @doc """
  One query job for `stream` after `cursor`: create, poll until complete,
  download.

  `opts`, besides the `Adapters.Adapter` ones (`:api_calls_used`,
  `:limit`):

    * `:transport` — the `SalesforceBulk20.Transport` (default
      `transport/0`).
    * `:max_polls` — polls before the job is a `:job_timeout` (default
      #{@max_polls}).
    * `:sleep` — how to wait, `(milliseconds -> any)` (default
      `Process.sleep/1`).
    * `:initial_window` — `false` to ignore the stream's
      `initial_window` (a repair re-sync; see "The first sync's
      window"). Default `true`.

  Returns `{:error, :job_timeout}` when the job is still in progress
  after `:max_polls` polls, and `{:error, %BudgetExhausted{}}` when the
  next call (create, poll or download) would overspend the source's
  `rate_budget`.
  """
  @impl true
  def fetch_batch(source, stream, conn, cursor, opts) do
    transport = Keyword.get(opts, :transport, transport())
    calls_used = Keyword.get(opts, :api_calls_used, 0)
    limit = Keyword.get(opts, :limit)
    budget = budget(source)

    windowed? = Keyword.get(opts, :initial_window, true) and initial_window?(stream, cursor)
    soql = soql(stream, cursor, limit, windowed?)
    opts = Keyword.put(opts, :operation, operation(stream))
    started_at = DateTime.utc_now()

    # Every call is budgeted before it is made: the create, each poll,
    # the download (PK-chunked downloads spend extra retrieves — accounted
    # after the fact, as the chunking is only known then).
    with :ok <- budget_check(budget, calls_used, 1),
         {:ok, job_id} <- transport.create_query_job(conn, soql, opts),
         {:ok, calls_used} <-
           poll_until_complete(transport, conn, job_id, budget, calls_used + 1, opts),
         :ok <- budget_check(budget, calls_used, 1),
         {:ok, %{records: records, pk_chunked?: chunked?}} <-
           transport.download_results(conn, job_id, opts),
         records = maybe_limit(records, limit),
         :ok <- check_cursor_fields(stream, records),
         :ok <- check_flag_fields(stream, records) do
      complete? = complete?(records, limit)

      next_cursor =
        records
        |> next_cursor(cursor, complete?, lookback(stream))
        |> window_cursor(stream, windowed?, complete?, started_at)

      {:ok,
       %{
         records: records,
         next_cursor: next_cursor,
         complete?: complete?,
         pk_chunked?: chunked?,
         api_calls_used: calls_used + download_calls(chunked?)
       }}
    end
  end

  defp lookback(%{lookback_seconds: seconds}) when is_integer(seconds) and seconds >= 0,
    do: seconds

  defp lookback(_stream), do: 0

  # The stream is still in its first sync while it has no cursor position,
  # or while its cursor is a backfill batch's keyset cursor marked as
  # windowed. A batch that catches up returns an unmarked cursor.
  defp initial_window?(stream, cursor) do
    cond do
      window_condition(stream) == nil -> false
      match?(%{@window_marker => true}, cursor) -> true
      true -> not position?(cursor)
    end
  end

  defp position?(%{@cursor_field => value}), do: not is_nil(value)
  defp position?(_cursor), do: false

  # For a stream with an `initial_window`: a cut windowed batch marks its
  # keyset cursor, so the rest of the backfill stays windowed; a batch
  # that caught up always returns a position, or every later sync would
  # be windowed again. An empty one (the window matched nothing) resumes
  # from the query's start less the lookback: every row stamped before
  # it was in the query's reach.
  defp window_cursor(cursor, stream, windowed?, complete?, started_at) do
    cond do
      window_condition(stream) == nil -> cursor
      not complete? and windowed? -> Map.put(cursor, @window_marker, true)
      not complete? or position?(cursor) -> cursor
      true -> %{@cursor_field => reach_back(datetime_literal(started_at), lookback(stream))}
    end
  end

  # The Bulk 2.0 job operation for the stream — `queryAll` also returns
  # deleted and archived rows; a merged-away row is a deleted row, so
  # `merges` implies it. The transport receives it as the `:operation`
  # option (`:query` | `:query_all`).
  defp operation(%{query_all: true}), do: :query_all
  defp operation(%{merges: true}), do: :query_all
  defp operation(_stream), do: :query

  # The fields the deletion and merge markers are read from: a queryAll
  # row without `IsDeleted` would land looking live, and a merging
  # stream's row without `MasterRecordId` would land a merge as a plain
  # deletion. Either refuses the batch before anything lands.
  defp check_flag_fields(stream, records) do
    with :ok <-
           require_field(stream, records, @deleted_field, operation(stream) == :query_all,
             as: "runs as queryAll",
             risk: "a deleted row would land looking live"
           ) do
      require_field(stream, records, @merged_field, match?(%{merges: true}, stream),
        as: "declares `merges true`",
        risk: "a merged-away row would land as a plain deletion"
      )
    end
  end

  defp require_field(_stream, _records, _field, false = _required?, _why), do: :ok

  defp require_field(stream, records, field, true = _required?, why) do
    case Enum.find(records, &(not Map.has_key?(&1, field))) do
      nil ->
        :ok

      row ->
        {:error,
         "stream #{inspect(stream.name)} #{why[:as]} but its rows carry no " <>
           "`#{field}` (row #{inspect(Map.get(row, @id_field))}): #{why[:risk]}. " <>
           "Add `#{field}` to the stream's `select`."}
    end
  end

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
  # its own); the static `where`, the first sync's window and the cursor
  # condition are appended, each in parentheses.
  defp soql(stream, cursor, limit, windowed?) do
    select = String.trim(stream.select || "")
    window = if windowed?, do: window_condition(stream)

    where =
      case Enum.reject([static_condition(stream), window, cursor_condition(cursor)], &is_nil/1) do
        [] -> ""
        conditions -> " WHERE " <> Enum.map_join(conditions, " AND ", &"(#{&1})")
      end

    base = "#{select}#{where} ORDER BY #{@cursor_field}, #{@id_field}"

    case limit do
      nil -> base
      n -> "#{base} LIMIT #{n}"
    end
  end

  defp static_condition(%{where: where}), do: condition(where)
  defp window_condition(%{initial_window: window}), do: condition(window)

  defp condition(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      condition -> condition
    end
  end

  defp condition(_text), do: nil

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

  # Polls until the job completes: each poll is a budgeted API call, the
  # wait between polls backs off exponentially up to a cap, and a job
  # still in progress after the last poll is a timeout — never read as
  # done. Returns the calls spent so far.
  defp poll_until_complete(transport, conn, job_id, budget, calls_used, opts) do
    poll = %{
      transport: transport,
      conn: conn,
      job_id: job_id,
      budget: budget,
      opts: opts,
      max_polls: Keyword.get(opts, :max_polls, @max_polls),
      backoff: Keyword.get(opts, :poll_backoff, @poll_backoff),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1)
    }

    poll(poll, 1, calls_used)
  end

  defp poll(%{max_polls: max_polls}, attempt, _calls_used) when attempt > max_polls,
    do: {:error, :job_timeout}

  defp poll(poll, attempt, calls_used) do
    with :ok <- budget_check(poll.budget, calls_used, 1),
         {:ok, state} <- poll.transport.job_state(poll.conn, poll.job_id, poll.opts) do
      after_poll(state, poll, attempt, calls_used + 1)
    end
  end

  defp after_poll(:completed, _poll, _attempt, calls_used), do: {:ok, calls_used}

  defp after_poll(:in_progress, poll, attempt, calls_used) do
    if attempt < poll.max_polls, do: poll.sleep.(backoff(poll.backoff, attempt))
    poll(poll, attempt + 1, calls_used)
  end

  # The wait after the `attempt`-th poll: initial · 2^(attempt − 1),
  # capped.
  defp backoff({initial, max}, attempt), do: min(initial * Integer.pow(2, attempt - 1), max)

  # PK-chunked downloads spend extra retrieve calls — accounted.
  defp download_calls(true), do: 3
  defp download_calls(false), do: 1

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
  # resume after it LESS the stream's lookback, so a row committed after
  # the query's snapshot with a stamp at or below that maximum is read by
  # the next run (the re-read overlap lands as identical no-ops). Records
  # carry ISO strings from the API; the comparison is on the parsed
  # instant when both sides parse, falling back to the string ordering.
  # The cursor never moves back past a plain cursor the batch started
  # from (the row that set the old maximum may have left the result set).
  #
  # A batch cut by the limit may have cut a tie: resume after its LAST
  # row, in the query's `SystemModstamp, Id` order, keyed on both — no
  # lookback inside a run; the batch that catches up applies it.
  #
  # An empty batch has caught up too. When the batch before it was full,
  # the run is still on that batch's keyset cursor `{T, Id}`: resume from
  # T less the lookback, as any caught-up batch does, or a row committed
  # late at or before T would be skipped forever (and a quiet stream would
  # keep the keyset cursor). A plain cursor already reaches back; it
  # stays as it is.
  defp next_cursor([], %{@cursor_field => value, @id_field => id}, _complete?, lookback)
       when not is_nil(value) and not is_nil(id),
       do: %{@cursor_field => reach_back(value, lookback)}

  defp next_cursor([], cursor, _complete?, _lookback), do: cursor || %{}

  defp next_cursor(records, _cursor, false = _complete?, _lookback) do
    last = List.last(records)
    %{@cursor_field => Map.fetch!(last, @cursor_field), @id_field => Map.fetch!(last, @id_field)}
  end

  defp next_cursor(records, cursor, true = _complete?, lookback) do
    resume_from =
      records
      |> Enum.map(&Map.get(&1, @cursor_field))
      |> Enum.max(&cursor_compare/2)
      |> reach_back(lookback)

    %{@cursor_field => not_before(resume_from, cursor)}
  end

  defp reach_back(value, 0), do: value

  defp reach_back(value, seconds) do
    case parse_dt(value) do
      {:ok, dt} -> dt |> DateTime.add(-seconds, :second) |> datetime_literal()
      :error -> value
    end
  end

  defp not_before(value, %{@cursor_field => previous} = cursor)
       when not is_map_key(cursor, @id_field) and not is_nil(previous) do
    if cursor_compare(previous, value), do: previous, else: value
  end

  defp not_before(value, _cursor), do: value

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
