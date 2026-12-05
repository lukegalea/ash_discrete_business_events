# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Mappings.Backfill do
  @moduledoc """
  The re-mapping backfill executor: applies a `MappingVersion` over the
  SourceRecords already landed, as a **derivation run**.

  A new mapping version only governs rows landed after it is active. This
  executor re-runs `Mappings.run/3` over every landed observation in a
  `fetched_at` range, folds each canonical fact through the ledger's
  truth-point register (`Ledger.Corrections`) and records only the
  difference:

    * an unseen truth point becomes a plain new event;
    * the same point holding the same data folds away;
    * the same point holding different data becomes a **superseding
      event** — the original is never rewritten.

  The same plan is the **what-if** on a draft mapping: with
  `dry_run?: true` (the default) nothing is written and nothing is
  emitted; the report is the diff the real run would apply.

      {:ok, report} =
        AshDiscreteBusinessEvents.Mappings.Backfill.run(
          host: MyApp.BusinessEvents,
          source_record: MyApp.Platform.SourceRecord,
          ledger: MyApp.Platform.Ledger,
          mapping_version: draft_or_active_version,
          range: %{from: ~U[2026-01-01 00:00:00Z], to: ~U[2026-07-01 00:00:00Z]},
          event_attrs: %{subject_type: "crm.opportunity", actor_type: "crm.system"}
        )

      # report.counts, report.changes (the diff), report.errors

      {:ok, report} = Backfill.run(opts ++ [dry_run?: false])

  ## Options

    * `:host`, `:source_record`, `:ledger` — the DSL host, the SourceRecord
      resource and the ledger resource.
    * `:mapping_version` — a `MappingVersion` record. A real run needs it
      `:active` (the ledger's provenance joins the active row); a dry-run
      accepts any status.
    * `:range` — `%{from: DateTime | nil, to: DateTime}`; `from` inclusive,
      `to` exclusive, over the observation instant (`fetched_at`). `to` is
      required: a run id that named an open range would name different
      inputs each day. `from` must not be before the region's latest
      retention cutoff (see "Purged history").
    * `:event_attrs` — the static ledger columns the mapping cannot supply
      (`:subject_type`, `:actor_type`, `:actor_external_id`,
      `:actor_display`, `:subject_resource`, `:context`).
    * `:dry_run?` — defaults to `true`.
    * `:actor`, `:tenant`, `:authorize?` — the caller's Ash context. The
      actor must be able to read the SourceRecord (this module reads the
      temporal history, which a single-instant Ash read cannot return) and,
      for a real run, to record on the ledger; the ledger's own policies
      then govern every write.

  ## Run identity and lineage

  The run id is content-derived (`Lineage.run_id/1`): the purpose, the
  landed range and the mapping version. The same backfill is the same run.
  A real run emits START, COMPLETE (or FAIL) with the mapping version as an
  input dataset and the region's ledger as the output; a dry-run emits
  nothing. Every event the run records carries `"remap_run_id"` in its
  provenance.

  ## Purged history

  `Retention.purge_ended_before/3` deletes the versions of a region that
  ended before a cutoff, and the `:at` and `:history` reads before that
  cutoff return only the versions that survived. A backfill over that
  time would re-map what survived as if it were everything, so it is
  refused: a range whose `from` is `nil` or earlier than the region's
  latest `:"retention.versions_purged"` cutoff (`Retention.purged_before/3`)
  returns `{:error, {:range_purged, %{from: from, purged_before: cutoff}}}`
  before anything is read or emitted, dry-run included. Purged time cannot
  be backfilled; start the range at the cutoff or later.

  ## Refusals

  A real run plans completely before it writes. If any landed row fails to
  map, nothing is written and the error names the rows (the dry-run report
  lists them too). A write failure part way stops the run; the events
  already recorded stand (the ledger is append-only) and running the same
  backfill again folds them away and finishes the rest.

  Running two backfills for the same region at once is the caller's to
  prevent: the register each plans against is a read of the ledger.
  """

  alias AshDiscreteBusinessEvents.{Info, Lineage, Mappings, Retention}
  alias AshDiscreteBusinessEvents.Ledger.Corrections

  @purpose :remap_backfill
  @event_attr_keys ~w(subject_type subject_resource actor_type actor_external_id actor_display context)a

  @type report :: %{
          run_id: String.t(),
          dry_run?: boolean(),
          counts: %{
            required(:rows) => non_neg_integer(),
            required(:new) => non_neg_integer(),
            required(:corrections) => non_neg_integer(),
            required(:unchanged) => non_neg_integer(),
            required(:skipped) => non_neg_integer(),
            required(:errors) => non_neg_integer()
          },
          changes: [map()],
          errors: [map()]
        }

  @doc "Plans the backfill and, unless `dry_run?: true` (the default), applies it. See the module doc."
  @spec run(keyword()) :: {:ok, report()} | {:error, term()}
  def run(opts) do
    with {:ok, ctx} <- context(opts),
         :ok <- authorize(ctx),
         :ok <- unpurged(ctx),
         {:ok, plan} <- plan(ctx) do
      if ctx.dry_run?, do: {:ok, report(ctx, plan)}, else: apply_plan(ctx, plan)
    end
  end

  # ── context ───────────────────────────────────────────────────────────

  defp context(opts) do
    dry_run? = Keyword.get(opts, :dry_run?, true)

    with {:ok, version} <- version(Keyword.get(opts, :mapping_version), dry_run?),
         {:ok, source} <- source(Keyword.get(opts, :host), version),
         {:ok, range} <- range(Keyword.get(opts, :range)) do
      versions = [Lineage.rules_dataset(version.mapping_name, version.version_hash)]

      {:ok,
       %{
         version: version,
         source: source,
         region: source.region,
         range: range,
         dry_run?: dry_run?,
         source_record: Keyword.fetch!(opts, :source_record),
         ledger: Keyword.fetch!(opts, :ledger),
         event_attrs:
           opts |> Keyword.get(:event_attrs, %{}) |> Map.new() |> Map.take(@event_attr_keys),
         actor: Keyword.get(opts, :actor),
         tenant: Keyword.get(opts, :tenant),
         authorize?: Keyword.get(opts, :authorize?, true),
         mapping_versions: versions,
         run_id:
           Lineage.run_id(%{
             purpose: @purpose,
             ledger_range: %{
               "source" => to_string(version.source_name),
               "stream" => to_string(version.stream_name),
               "region" => to_string(source.region),
               "from" => range.from && DateTime.to_iso8601(range.from),
               "to" => DateTime.to_iso8601(range.to)
             },
             mapping_versions: versions
           })
       }}
    end
  end

  defp version(
         %{
           artifact: %{},
           mapping_name: _,
           version_hash: _,
           source_name: _,
           stream_name: _,
           status: :active
         } = v,
         _
       ),
       do: {:ok, v}

  defp version(
         %{
           artifact: %{},
           mapping_name: _,
           version_hash: _,
           source_name: _,
           stream_name: _,
           status: _
         } = v,
         true
       ),
       do: {:ok, v}

  defp version(%{artifact: %{}, status: status}, false),
    do: {:error, {:mapping_version_not_active, status}}

  defp version(_other, _dry_run?), do: {:error, :mapping_version_required}

  defp source(host, version) when is_atom(host) and not is_nil(host) do
    case Info.source(host, version.source_name) do
      nil -> {:error, {:unknown_source, version.source_name}}
      source -> {:ok, source}
    end
  end

  defp source(_host, _version), do: {:error, :host_required}

  defp range(%{to: %DateTime{} = to} = range) do
    case Map.get(range, :from) do
      nil -> {:ok, %{from: nil, to: to}}
      %DateTime{} = from -> {:ok, %{from: from, to: to}}
      _ -> {:error, :range_required}
    end
  end

  defp range(_), do: {:error, :range_required}

  # ── authority ─────────────────────────────────────────────────────────

  defp authorize(%{authorize?: false}), do: :ok

  defp authorize(ctx) do
    can_opts = [tenant: ctx.tenant, maybe_is: false]

    cond do
      not Ash.can?({ctx.source_record, :read}, ctx.actor, can_opts) ->
        {:error, :forbidden}

      not ctx.dry_run? and not Ash.can?({ctx.ledger, :record}, ctx.actor, can_opts) ->
        {:error, :forbidden}

      true ->
        :ok
    end
  end

  # ── purged history ────────────────────────────────────────────────────

  defp unpurged(ctx) do
    case Retention.purged_before(ctx.source_record, ctx.ledger, ctx.region) do
      nil ->
        :ok

      cutoff ->
        if is_nil(ctx.range.from) or DateTime.before?(ctx.range.from, cutoff),
          do: {:error, {:range_purged, %{from: ctx.range.from, purged_before: cutoff}}},
          else: :ok
    end
  end

  # ── plan: read, map, classify — no writes ─────────────────────────────

  defp plan(ctx) do
    initial = %{
      register: Corrections.seed(ctx.ledger, ctx.region),
      changes: [],
      errors: [],
      rows: 0,
      unchanged: 0,
      skipped: 0
    }

    plan =
      ctx
      |> landed()
      |> Enum.reduce(initial, &plan_row(&1, &2, ctx))

    {:ok, %{plan | changes: Enum.reverse(plan.changes), errors: Enum.reverse(plan.errors)}}
  end

  # Raw SQL on purpose, read-only: the history of a temporal resource is
  # every version, which a single-instant Ash read cannot return
  # (`Ledger.Corrections.seed/2` reads the ledger the same way).
  defp landed(ctx) do
    repo = AshPostgres.DataLayer.Info.repo(ctx.source_record)
    table = AshPostgres.DataLayer.Info.table(ctx.source_record)

    {lower, params} =
      case ctx.range.from do
        nil -> {"", []}
        from -> {" AND fetched_at >= $5", [from]}
      end

    %{rows: rows} =
      repo.query!(
        "SELECT external_id, raw_payload, fetched_at FROM #{table} " <>
          "WHERE source = $1 AND stream = $2 AND region = $3 AND fetched_at < $4" <>
          lower <> " ORDER BY fetched_at, external_id",
        [
          to_string(ctx.version.source_name),
          to_string(ctx.version.stream_name),
          to_string(ctx.region),
          ctx.range.to
        ] ++ params
      )

    rows
  end

  defp plan_row([external_id, payload, fetched_at], acc, ctx) do
    acc = %{acc | rows: acc.rows + 1}

    case Mappings.run(ctx.version, payload, source_record_id: external_id) do
      {:ok, canonical} ->
        classify(acc, external_id, canonical)

      {:ok, :skipped, _reason} ->
        %{acc | skipped: acc.skipped + 1}

      {:error, reason} ->
        error = %{subject: external_id, fetched_at: fetched_at, reason: reason}
        %{acc | errors: [error | acc.errors]}
    end
  end

  defp classify(acc, subject, canonical) do
    index = length(acc.changes)

    case Corrections.classify(acc.register, subject, canonical.occurred_at, canonical.data) do
      :duplicate ->
        %{acc | unchanged: acc.unchanged + 1}

      outcome ->
        {kind, supersedes, before} = describe(outcome, acc.register, subject, canonical)

        change = %{
          index: index,
          kind: kind,
          subject: subject,
          occurred_at: canonical.occurred_at,
          supersedes: supersedes,
          before: before,
          after: canonical.data,
          canonical: canonical
        }

        register =
          Corrections.put(
            acc.register,
            subject,
            canonical.occurred_at,
            canonical.data,
            "planned:#{index}"
          )

        %{acc | register: register, changes: [change | acc.changes]}
    end
  end

  defp describe(:new, _register, _subject, _canonical), do: {:new, nil, nil}

  defp describe({:correction, %{event_id: id}}, register, subject, canonical) do
    point = Corrections.point_key(canonical.occurred_at)
    {:correction, id, register.points[subject][point].data}
  end

  # ── apply: record the planned events, in order ────────────────────────

  defp apply_plan(_ctx, %{errors: [_ | _] = errors} = plan) do
    {:error, {:unmappable, %{errors: errors, rows: plan.rows}}}
  end

  defp apply_plan(ctx, plan) do
    job =
      Lineage.job(:remap,
        mapping: ctx.version.mapping_name,
        source: ctx.version.source_name,
        stream: ctx.version.stream_name,
        region: ctx.region,
        mapping_versions: [{ctx.version.mapping_name, ctx.version.version_hash}]
      )

    Lineage.emit_start(job, ctx.run_id)

    try do
      case record_all(ctx, plan) do
        {:ok, recorded} ->
          Lineage.emit_complete(job, ctx.run_id,
            counts: %{Lineage.ledger_dataset(ctx.region) => map_size(recorded)}
          )

          {:ok, report(ctx, plan)}

        {:error, reason} ->
          Lineage.emit_fail(job, ctx.run_id, :remap_backfill_failed)
          {:error, reason}
      end
    rescue
      reason ->
        Lineage.emit_fail(job, ctx.run_id, reason)
        reraise reason, __STACKTRACE__
    end
  end

  defp record_all(ctx, plan) do
    ash_opts = [actor: ctx.actor, tenant: ctx.tenant, authorize?: ctx.authorize?]

    Enum.reduce_while(plan.changes, {:ok, %{}}, fn change, {:ok, recorded} ->
      attrs = event_attrs(ctx, change, recorded)

      case ctx.ledger.record(attrs, ash_opts) do
        {:ok, event} ->
          {:cont, {:ok, Map.put(recorded, change.index, event.id)}}

        {:error, error} ->
          {:halt, {:error, {:write_failed, %{recorded: map_size(recorded), error: error}}}}
      end
    end)
  end

  defp event_attrs(ctx, change, recorded) do
    canonical = change.canonical

    Map.merge(ctx.event_attrs, %{
      event_kind: canonical.event_kind,
      region: ctx.region,
      residency_tag: to_string(ctx.region),
      subject_external_id: change.subject,
      subject_stream: ctx.version.stream_name,
      occurred_at: canonical.occurred_at,
      provenance: Map.put(canonical.provenance, "remap_run_id", ctx.run_id),
      supersedes_event_id: resolve(change.supersedes, recorded),
      process_ref: Map.get(canonical, :process_ref),
      data: canonical.data
    })
  end

  defp resolve("planned:" <> index, recorded), do: Map.fetch!(recorded, String.to_integer(index))
  defp resolve(id, _recorded), do: id

  # ── the report ────────────────────────────────────────────────────────

  defp report(ctx, plan) do
    new = Enum.count(plan.changes, &(&1.kind == :new))

    %{
      run_id: ctx.run_id,
      dry_run?: ctx.dry_run?,
      counts: %{
        rows: plan.rows,
        new: new,
        corrections: length(plan.changes) - new,
        unchanged: plan.unchanged,
        skipped: plan.skipped,
        errors: length(plan.errors)
      },
      changes: Enum.map(plan.changes, &Map.delete(&1, :canonical)),
      errors: plan.errors
    }
  end
end
