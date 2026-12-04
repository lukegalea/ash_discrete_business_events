# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Adapters.Sync do
  @moduledoc """
  The sync job template — the shape BIZEV-7's adapter (and every later
  adapter) is driven by: resolve the conn at the auth edge, emit lineage
  START, fetch batches and land every record through the land action,
  emit lineage COMPLETE with facet-level counts — or FAIL, loudly, at
  budget exhaustion or any transport failure. **The feed pauses, it does
  not degrade**: a failed sync leaves the cursor where the last
  completed batch ended, and the next sync resumes from it.

  Cursor state is DATA: the caller passes the water mark (`:cursor`) it
  keeps on its sync-run record, and the summary returns the cursor to
  store. Nothing cursor-shaped travels in job args.

  ## Options

    * `:source`, `:stream` — the declared `t:Dsl.Source.t/0` and its
      stream (from `AshDiscreteBusinessEvents.Info`).
    * `:source_record` — the host's SourceRecord resource.
    * `:cursor` — the resume water mark (a map keyed by the adapter's
      cursor field); `nil` syncs from the beginning (a fresh stream or a
      deliberate full re-sync). A stream's `initial_window` applies to a
      `nil` cursor too, so such a re-sync does not see records outside
      the window: a record that had already landed and was deleted since
      keeps its last landed version. Pass `initial_window: false` for a
      repair re-sync that must see them.
    * `:initial_window` — `false` to ignore the stream's
      `initial_window` for this run (handed to the adapter's
      `fetch_batch/5`); default `true`.
    * `:fetched_at` — the observation instant stamped on landed records;
      defaults to now (the corpus import passes each run's manifest
      instant for determinism).
    * `:region`, `:residency_tag` — the admission target (default the
      source's region; tag defaults to the region's name). `:region`
      must be one of the stream's allowed regions
      (`Dsl.Source.allowed_regions/2`). A stream with a
      `region_resolver` (its own or its source's) takes neither: each
      record's region is its own.
    * `:lineage_job` — a `Lineage.job/2` descriptor; `nil` (tests) skips
      lineage emission.
    * `:sync_run` — the caller's reference for this run (its sync-run
      record's id: a string or an integer). Stamped on every version the
      run lands as `source_metadata["sync_run"]`, and returned in the
      summary; see "The versions a run landed". Without it nothing is
      stamped.
    * `:max_batches` — safety cap on batches per run (default 100).
    * `:limit` — per-batch record cap handed to the adapter.
    * `:adapter_opts` — further options handed to the adapter's
      `fetch_batch/5` on every batch (for Bulk 2.0: `:max_polls`,
      `:poll_backoff`, `:sleep`).
    * `:adapter`, `:auth_provider` — overrides (tests; otherwise the
      source's `adapter` and the configured auth edge).

  ## Deletions

  When the adapter reports a fetched row as deleted (its optional
  `deleted?/2` callback; for Bulk 2.0 a `query_all` stream's row whose
  `IsDeleted` is `"true"`), the version that row lands carries
  `source_metadata["deleted"] = true`: one marker downstream code reads,
  whatever the source calls its flag. A live row's version carries no
  `"deleted"` key. The raw payload keeps the source's own flag as sent.
  An identical re-observation lands nothing, so the marker stays on the
  version that landed the deletion; a row restored in the source lands
  a new version without it.

  A source that merges duplicates deletes the losing record and names the
  survivor (Salesforce: `MasterRecordId`). When the adapter also reports
  the survivor of a deleted row (its optional `merged_into/2` callback;
  for Bulk 2.0 a deleted row with a non-empty `MasterRecordId`), that
  version carries `source_metadata["merged_into"] = <survivor external
  id>` alongside `"deleted" => true`. A plain deletion carries only
  `"deleted"`; a live or restored version carries neither. The raw
  payload is untouched.

  ## Region per record

  A stream with a `region_resolver` (`{module, function, args}`: the
  stream's own, or else its source's) has each record's region resolved
  before any of its batch lands:
  `apply(module, function, [raw_row | args])` returns `{:ok, region}`,
  admitted when the region is the source's `region` or one of its
  `regions` (whichever resolver answered), landing with that region and
  its name as the residency tag; or `{:error, reason}`. A row whose
  resolver errors, returns anything else, or names a region the source
  does not allow is REFUSED: it does not land, under its region or any
  default, and the summary reports it. The cursor still moves past it —
  a refused row is the host's to act on (fix the data or the resolver,
  then resync from an earlier cursor), not a stall for every later row.
  A resolver that raises fails the run before the batch lands anything.

  ## The versions a run landed

  With `:sync_run`, every version the run lands carries the reference in
  `source_metadata["sync_run"]`. An identical re-observation lands
  nothing, so it keeps the reference of the run that DID land it: the
  versions stamped with a run's reference are exactly the versions that
  run landed. `landed_versions/2` selects them — every version, the
  ones a later run has since superseded included — for a downstream step
  (map, project, notify) that works on what one run brought in.

  ## Returns

    * `{:ok, %{landed:, batches:, cursor:, api_calls_used:, refused:,
      sync_run:}}` — landed counts NEW periods (identical re-observations
      are temporal no-ops and don't count); `cursor` is the resume point
      to persist; `refused` lists the refused rows in order, each
      `%{external_id:, reason:}` with `reason` one of
      `{:resolver_error, term}`, `{:region_not_allowed, region}` or
      `{:invalid_resolver_return, term}` (always `[]` without a
      resolver); `sync_run` is the `:sync_run` given, or `nil`.
    * `{:error, term}` — the job failed visibly. `Adapters.BudgetExhausted`
      and `Adapters.JobTimeout` (the source's job did not complete within
      the adapter's poll limit) carry what the completed portion achieved
      (`landed`, `cursor`, `refused`); park the cursor there.
  """

  import Ecto.Query, only: [from: 2]

  alias AshDiscreteBusinessEvents.Adapters.AuthProvider
  alias AshDiscreteBusinessEvents.Adapters.BudgetExhausted
  alias AshDiscreteBusinessEvents.Adapters.JobTimeout
  alias AshDiscreteBusinessEvents.Dsl.Source
  alias AshDiscreteBusinessEvents.Lineage

  @default_max_batches 100

  @spec run(keyword()) ::
          {:ok,
           %{
             landed: non_neg_integer(),
             batches: pos_integer(),
             cursor: map(),
             api_calls_used: non_neg_integer(),
             refused: [%{external_id: String.t(), reason: term()}],
             sync_run: String.t() | integer() | nil
           }}
          | {:error, term()}
  def run(opts) do
    source = Keyword.fetch!(opts, :source)
    stream = Keyword.fetch!(opts, :stream)
    source_record = Keyword.fetch!(opts, :source_record)
    adapter = Keyword.get(opts, :adapter, source.adapter)

    job = Keyword.get(opts, :lineage_job)
    run_id = Lineage.run_id(:operational)

    try do
      lineage_wrap(job, run_id, fn ->
        with {:ok, conn} <- resolve_conn(opts, source) do
          sync_loop(adapter, source, stream, source_record, conn, opts)
        end
      end)
    rescue
      error -> {:error, error}
    catch
      :throw, value -> {:error, value}
    end
  end

  defp lineage_wrap(nil, _run_id, fun), do: fun.()

  defp lineage_wrap(job, run_id, fun) do
    Lineage.run(job, run_id, fn ->
      case fun.() do
        {:ok, summary} = ok ->
          Lineage.emit_complete(job, run_id, counts: %{raw_dataset(job) => summary.landed})
          ok

        # A skipped-with-reason is a completed run that moved nothing.
        other ->
          other
      end
    end)
  end

  defp raw_dataset(job) do
    # job is a :sync descriptor — its name is bizev.sync.<source>.<stream>;
    # the dataset mirrors it.
    "bizev.raw." <> String.replace_prefix(job.name, "bizev.sync.", "")
  end

  defp resolve_conn(opts, source) do
    case Keyword.get(opts, :auth_provider) || AuthProvider.resolve(source) do
      {:ok, conn} ->
        {:ok, conn}

      {:error, :no_auth_provider} ->
        raise "no auth provider configured (config :ash_discrete_business_events, :auth_provider) — a source that cannot authenticate is a failed sync, never an anonymous one"

      {:error, reason} ->
        raise "auth edge failed: #{inspect(reason)}"

      provider when is_atom(provider) ->
        provider.resolve(source)
    end
  end

  defp sync_loop(adapter, source, stream, source_record, conn, opts) do
    cursor = Keyword.get(opts, :cursor)
    max_batches = Keyword.get(opts, :max_batches, @default_max_batches)
    resolver = Source.region_resolver(source, stream)
    allowed_regions = Source.allowed_regions(source, stream)
    check_run_wide_region!(stream, resolver, allowed_regions, opts)
    sync_run = sync_run!(opts)
    region = Keyword.get(opts, :region, source.region)
    residency_tag = Keyword.get(opts, :residency_tag, to_string(region))
    fetched_at = Keyword.get(opts, :fetched_at) || DateTime.utc_now()

    state = %{
      adapter: adapter,
      source: source,
      stream: stream,
      source_record: source_record,
      conn: conn,
      region: region,
      residency_tag: residency_tag,
      resolver: resolver,
      marks_deletions?:
        Code.ensure_loaded?(adapter) and function_exported?(adapter, :deleted?, 2),
      marks_merges?:
        Code.ensure_loaded?(adapter) and function_exported?(adapter, :merged_into, 2),
      sync_run: sync_run,
      adapter_opts: Keyword.get(opts, :adapter_opts, []),
      initial_window: initial_window!(opts),
      allowed_regions: allowed_regions,
      fetched_at: fetched_at,
      limit: Keyword.get(opts, :limit),
      transport: Keyword.get(opts, :transport),
      cursor: cursor,
      landed: 0,
      refused: [],
      batches: 0,
      api_calls_used: 0,
      run_started_at: DateTime.utc_now()
    }

    run_batches(state, max_batches)
  end

  defp run_batches(state, remaining)

  defp run_batches(state, 0) do
    {:ok, summary(state)}
  end

  defp run_batches(state, remaining) do
    batch_opts =
      [
        limit: state.limit,
        api_calls_used: state.api_calls_used,
        transport: state.transport,
        initial_window: state.initial_window
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Keyword.merge(state.adapter_opts)

    case state.adapter.fetch_batch(
           state.source,
           state.stream,
           state.conn,
           state.cursor,
           batch_opts
         ) do
      {:ok, batch} ->
        state = %{state | api_calls_used: batch.api_calls_used || state.api_calls_used}
        {landed, refused} = land_records(state, batch.records)

        state = %{
          state
          | landed: state.landed + landed,
            refused: state.refused ++ refused,
            batches: state.batches + 1,
            cursor: batch.next_cursor || state.cursor
        }

        if batch.complete? do
          {:ok, summary(state)}
        else
          run_batches(state, remaining - 1)
        end

      {:error, %BudgetExhausted{} = exhausted} ->
        raise %BudgetExhausted{
          exhausted
          | landed: state.landed,
            cursor: last_completed_cursor(state),
            refused: state.refused
        }

      {:error, :job_timeout} ->
        raise JobTimeout,
          landed: state.landed,
          batches: state.batches,
          cursor: last_completed_cursor(state),
          refused: state.refused

      {:error, reason} ->
        raise "sync batch failed: #{inspect(reason)}"
    end
  end

  # A run-wide region would contradict the per-record one, and must be a
  # region the stream may land in.
  defp check_run_wide_region!(stream, resolver, allowed_regions, opts) do
    cond do
      resolver != nil and
          (Keyword.has_key?(opts, :region) or Keyword.has_key?(opts, :residency_tag)) ->
        raise ArgumentError,
              "stream #{inspect(stream.name)} resolves each record's region (region_resolver); " <>
                "`:region` and `:residency_tag` cannot set one for the whole run"

      Keyword.has_key?(opts, :region) and opts[:region] not in allowed_regions ->
        raise ArgumentError,
              "`:region` #{inspect(opts[:region])} is not one of stream " <>
                "#{inspect(stream.name)}'s allowed regions #{inspect(allowed_regions)}"

      true ->
        :ok
    end
  end

  defp initial_window!(opts) do
    case Keyword.get(opts, :initial_window, true) do
      window when is_boolean(window) ->
        window

      other ->
        raise ArgumentError, "`:initial_window` must be a boolean; got #{inspect(other)}"
    end
  end

  # Records land through the LAND action — the typed boundary where
  # admission, idempotency and lineage attach (§1.2). A record that opens
  # a new period counts as landed; an identical re-observation is a
  # temporal no-op and does not. Rows' regions are resolved for the whole
  # batch before anything lands. A row lands exactly as fetched.
  defp land_records(state, records) do
    {admitted, refused} = admit(state, records)

    landed =
      Enum.count(admitted, fn {record, target} -> land_record(state, record, target) end)

    {landed, refused}
  end

  defp admit(%{resolver: nil} = state, records) do
    {Enum.map(records, &{&1, {state.region, state.residency_tag}}), []}
  end

  defp admit(state, records) do
    {admitted, refused} =
      Enum.reduce(records, {[], []}, fn record, {admitted, refused} ->
        case resolve_region(state, record) do
          {:ok, region} ->
            {[{record, {region, Atom.to_string(region)}} | admitted], refused}

          {:refused, reason} ->
            {admitted, [%{external_id: external_id(state, record), reason: reason} | refused]}
        end
      end)

    {Enum.reverse(admitted), Enum.reverse(refused)}
  end

  defp resolve_region(%{resolver: {module, function, args}} = state, record) do
    case apply(module, function, [record | args]) do
      {:ok, region} when is_atom(region) and not is_nil(region) ->
        if region in state.allowed_regions,
          do: {:ok, region},
          else: {:refused, {:region_not_allowed, region}}

      {:error, reason} ->
        {:refused, {:resolver_error, reason}}

      other ->
        {:refused, {:invalid_resolver_return, other}}
    end
  end

  defp land_record(state, record, {region, residency_tag}) do
    landed =
      state.source_record.land!(%{
        source: state.source.name,
        stream: state.stream.name,
        external_id: external_id(state, record),
        region: region,
        residency_tag: residency_tag,
        raw_payload: record,
        cursor: %{to_string(state.source.cursor) => Map.get(record, cursor_field(state))},
        fetched_at: state.fetched_at,
        source_metadata: source_metadata(state, record)
      })

    # A NEW period carries the WRITE's recorded_at (the temporal
    # machinery stamps it on create and on split); an identical
    # re-observation returns the EXISTING period — a temporal no-op —
    # whose recorded_at predates this run. (The period row's id is NOT
    # the signal: a transition's new version reuses the identity's row
    # id, and the split-off history re-inserts with it.)
    DateTime.compare(landed.recorded_at, state.run_started_at) != :lt
  end

  defp source_metadata(state, record) do
    %{"adapter" => inspect(state.adapter)}
    |> put_unless_nil("sync_run", state.sync_run)
    |> put_deletion(state, record)
  end

  # A merge is a deletion that names its survivor: `"merged_into"` is
  # only ever stamped next to `"deleted" => true`.
  defp put_deletion(metadata, state, record) do
    if deleted?(state, record) do
      metadata
      |> Map.put("deleted", true)
      |> put_unless_nil("merged_into", merged_into(state, record))
    else
      metadata
    end
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)

  defp deleted?(%{marks_deletions?: false}, _record), do: false
  defp deleted?(state, record), do: state.adapter.deleted?(state.stream, record) == true

  defp merged_into(%{marks_merges?: false}, _record), do: nil

  defp merged_into(state, record) do
    case state.adapter.merged_into(state.stream, record) do
      survivor when is_binary(survivor) and survivor != "" -> survivor
      _ -> nil
    end
  end

  defp sync_run!(opts) do
    case Keyword.get(opts, :sync_run) do
      run when is_nil(run) or is_binary(run) or is_integer(run) ->
        run

      other ->
        raise ArgumentError,
              "`:sync_run` must be a string or an integer (the sync-run record's id); " <>
                "got #{inspect(other)}"
    end
  end

  defp external_id(_state, record), do: Map.fetch!(record, "Id")

  defp cursor_field(state), do: state.adapter.cursor_field(state.stream)

  # The cursor to park on failure: the LAST COMPLETED batch's cursor —
  # never the failed batch's partial view.
  defp last_completed_cursor(state), do: state.cursor

  defp summary(state) do
    %{
      landed: state.landed,
      batches: state.batches,
      cursor: state.cursor,
      api_calls_used: state.api_calls_used,
      refused: state.refused,
      sync_run: state.sync_run
    }
  end

  @doc """
  Every version of `source_record` that the run `sync_run` landed (see
  "The versions a run landed"), oldest observation first — the versions
  a later run has since superseded included.

  Reads the table's history directly, as `Mappings.Backfill` does: a
  temporal read through Ash returns the versions valid at one instant,
  never a run's worth of history, so this read does not pass through the
  resource's policies. Call it where the caller is already entitled to
  the raw layer (the sync job, a derivation run). For a policy-governed
  read of the CURRENT versions a run landed, filter the resource's read
  on `source_metadata["sync_run"]` instead.

  The rows are the resource's structs. On a large raw table, index the
  reference: `CREATE INDEX … ON <table> ((source_metadata->>'sync_run'))`.
  """
  @spec landed_versions(module(), String.t() | integer()) :: [struct()]
  def landed_versions(source_record, sync_run)
      when is_binary(sync_run) or is_integer(sync_run) do
    repo = AshPostgres.DataLayer.Info.repo(source_record)
    reference = to_string(sync_run)

    repo.all(
      from(s in source_record,
        where: fragment("?->>'sync_run'", s.source_metadata) == ^reference,
        order_by: [asc: s.fetched_at, asc: s.external_id, asc: fragment("lower(?)", s.valid_at)]
      )
    )
  end
end
