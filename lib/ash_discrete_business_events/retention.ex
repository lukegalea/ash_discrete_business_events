# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Retention do
  @moduledoc """
  Retention & GDPR for the raw layer (design §9 risk 5) — explicitly
  scoped to the raw payloads; ADR 0024's platform-wide erasure is NOT
  resolved here.

  The raw table is a plain table, created and changed by
  `mix ash.codegen` from the resource. Every landed version of a record
  is a row whose period is `valid_at = [fetched_at, next observation)`;
  the current version's period is open-ended.

  ## Purging ended versions

  `purge_ended_before/3` deletes the versions of one region whose period
  ended before a cutoff (`upper(valid_at) < cutoff`), in batches, each
  batch in its own short transaction. It never deletes an open-ended
  version, so the current version of every record stays however long
  ago the record was first seen and however long it has gone unchanged.
  A record whose last version was closed without a successor loses that
  version only once its end is before the cutoff.

  Like `erase_subject/5`, it deletes with SQL through the resource's repo
  (neither is an Ash action, so no policy runs): a tombstone,
  `:"retention.versions_purged"`, is recorded first, then the rows are
  deleted. Tenancy is applied by the function (see its `:tenant`
  option). The `:source_record` resource macro declares the index the
  predicate uses (`source_record_ended_versions_index`, on `region` and
  `upper(valid_at)` where the period is bounded), so `mix ash.codegen`
  writes it into the host's migrations.

  The package owns no processes: the host schedules the purge. An Oban
  cron worker:

      defmodule MyApp.Workers.PurgeEndedSourceVersions do
        use Oban.Worker, queue: :maintenance, max_attempts: 3

        @impl Oban.Worker
        def perform(_job) do
          cutoff = DateTime.add(DateTime.utc_now(), -365, :day)

          for region <- [:us, :ca] do
            {:ok, _counts} =
              AshDiscreteBusinessEvents.Retention.purge_ended_before(
                MyApp.Platform.SourceRecord,
                cutoff,
                ledger: MyApp.Platform.Ledger,
                region: region
              )
          end

          :ok
        end
      end

      # config/config.exs
      config :my_app, Oban,
        plugins: [
          {Oban.Plugins.Cron,
           crontab: [{"0 3 * * *", MyApp.Workers.PurgeEndedSourceVersions}]}
        ]

  The table is not partitioned: a table partitioned by `fetched_at`
  needs `fetched_at` in its primary key and identity, which then no
  longer keep two versions of one record from overlapping. The README's
  *Retention* section has the full reasoning and what partitioning
  would need.

  ## Erasure-as-event

  `erase_subject/5` records the tombstone FIRST —
  `:"retention.subject_erased"`, subject descriptor = the erased
  subject — then deletes the subject's raw rows through the table
  machinery. The ledger's canonical payloads stay: they are
  PII-minimal by design (BIZEV-5's mapping rules — structural facts
  only), and the tombstone is the ledger's native answer to GDPR.

  ## Tombstones in a host's ledger

  `tombstone/5` is the tombstone's shape as data — the record input
  `purge_ended_before/3` and `erase_subject/5` write — so a host whose
  erasure is not this module's (a crypto-shred, say) records the same
  fact in the same vocabulary. Both take `:record_opts` (passed to the
  ledger's `record!`: a multitenant host's `tenant:`, `actor:`,
  `authorize?:`) and `:context` (the row's `context` map, where a host's
  ownership or attribution rides); without them the tombstone is
  recorded as before.

  ## The honesty note (re-sync after erasure)

  Erasure is LOCAL retention, not source revision: the SOURCE still
  holds its data, and the next sync re-lands the subject's current
  state as NEW history (fresh periods, fresh cursor positions). The
  erased instants stay erased — a re-sync never resurrects purged
  history, it re-observes the present.
  """

  @table_re ~r/\A[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?\z/

  @default_batch_size 1000

  @doc "The raw table's name for a SourceRecord resource."
  @spec table(module()) :: String.t()
  def table(source_record) do
    AshPostgres.DataLayer.Info.table(source_record)
  end

  @doc "The repo for a SourceRecord resource."
  @spec repo(module()) :: module()
  def repo(source_record) do
    AshPostgres.DataLayer.Info.repo(source_record)
  end

  # ── purging ended versions ────────────────────────────────────────────

  @doc """
  Deletes the versions of one region whose period ended before `cutoff`
  (`upper(valid_at) < cutoff`), in batches. A version with an
  open-ended period — the current version of a record — is never
  deleted. Returns `{:ok, %{deleted: n, batches: b}}`, where `b` counts
  the batches that deleted at least one row.

  `target` is a SourceRecord resource (its repo, table and schema are
  read from it) or `[repo: MyApp.Repo, table: "source_records"]` (the
  table may be schema-qualified, `"schema.table"`).

  Options:

    * `:ledger` — required; the ledger the tombstone is recorded in.
    * `:region` — required, an atom; only this region's versions are
      deleted (retention is region-scoped, §6), and the tombstone is
      recorded in it.
    * `:batch_size` — rows per batch, a positive integer, default
      #{@default_batch_size}. Each batch is one `DELETE` in its own
      transaction, so locks are held briefly; batches run until one
      deletes fewer rows than `:batch_size`. Call it outside a
      transaction, or the batches commit together with it.
    * `:tenant` — for a resource with attribute multitenancy: only that
      tenant's versions are deleted. Required unless the resource's
      multitenancy is `global?`, as for an Ash read (without it:
      `{:error, :tenant_required}`). A resource with context
      (schema) multitenancy is refused; pass
      `[repo: ..., table: "<tenant schema>.<table>"]` instead.
    * `:record_opts`, `:context`, `:residency_tag` — how the tombstone
      is recorded (see "Tombstones in a host's ledger").

  When there is anything to delete, a `:"retention.versions_purged"`
  tombstone is recorded FIRST, carrying the table, the region and the
  cutoff (structural facts, never payloads); when there is nothing, no
  tombstone is recorded and nothing is deleted. A refused tombstone
  raises and deletes nothing.

  Deletion is SQL through the repo, as for `erase_subject/5`: no Ash
  action and no policy runs, so call it from trusted code (a scheduled
  job), never on behalf of a user.
  """
  @spec purge_ended_before(module() | keyword(), DateTime.t(), keyword()) ::
          {:ok, %{deleted: non_neg_integer(), batches: non_neg_integer()}}
          | {:error, {:missing_option, atom()} | :tenant_required}
  def purge_ended_before(target, %DateTime{} = cutoff, opts) when is_list(opts) do
    batch_size = batch_size!(opts)

    with {:ok, ledger} <- fetch_opt(opts, :ledger),
         {:ok, region} <- fetch_opt(opts, :region),
         :ok <- region!(region),
         {:ok, scope} <- purge_scope(target, region, cutoff, opts) do
      if ended_versions?(scope) do
        record_tombstone(
          ledger,
          region,
          :"retention.versions_purged",
          scope.name,
          %{
            "table" => scope.name,
            "region" => to_string(region),
            "ended_before" => DateTime.to_iso8601(cutoff)
          },
          opts
        )

        purge_batches(scope, batch_size, %{deleted: 0, batches: 0})
      else
        {:ok, %{deleted: 0, batches: 0}}
      end
    end
  end

  def purge_ended_before(_target, cutoff, opts) when is_list(opts) do
    raise ArgumentError, "the cutoff must be a DateTime, got: #{inspect(cutoff)}"
  end

  defp batch_size!(opts) do
    case Keyword.get(opts, :batch_size, @default_batch_size) do
      size when is_integer(size) and size > 0 ->
        size

      other ->
        raise ArgumentError, ":batch_size must be a positive integer, got: #{inspect(other)}"
    end
  end

  defp region!(region) when is_atom(region) and not is_nil(region), do: :ok

  defp region!(region) do
    raise ArgumentError, ":region must be an atom, got: #{inspect(region)}"
  end

  # The table, the repo, and the WHERE clause with its params that every
  # statement of one purge shares: `$1` is the region, `$2` the cutoff,
  # and `$3` the tenant column's value when there is one.
  defp purge_scope(target, region, cutoff, opts) when is_list(target) do
    if Keyword.has_key?(opts, :tenant) do
      raise ArgumentError,
            ":tenant needs a resource; with [repo:, table:] name the tenant's table instead"
    end

    with {:ok, repo} <- fetch_opt(target, :repo),
         {:ok, table} <- fetch_opt(target, :table) do
      parts = table_parts!(table)
      {:ok, scope(repo, qualify(parts, parts.name), table, [to_string(region), cutoff], nil)}
    end
  end

  defp purge_scope(resource, region, cutoff, opts) when is_atom(resource) do
    parts = %{schema: AshPostgres.DataLayer.Info.schema(resource), name: table(resource)}

    with {:ok, tenant} <- tenant_filter(resource, Keyword.get(opts, :tenant)) do
      qualified = qualify(parts, parts.name)
      {:ok, scope(repo(resource), qualified, parts.name, [to_string(region), cutoff], tenant)}
    end
  end

  @ended_where "region = $1 AND NOT upper_inf(valid_at) AND upper(valid_at) < $2"

  defp scope(repo, qualified, name, params, nil) do
    %{repo: repo, table: qualified, name: name, where: @ended_where, params: params}
  end

  defp scope(repo, qualified, name, params, {column, value}) do
    %{
      repo: repo,
      table: qualified,
      name: name,
      where: @ended_where <> " AND #{quote_ident(column)} = $3",
      params: params ++ [value]
    }
  end

  # Mirrors Ash's attribute multitenancy for a read: the tenant goes
  # through `Ash.ToTenant` and the resource's `parse_attribute`, and is
  # required unless the multitenancy is `global?`. `{:ok, nil}` means no
  # tenant column to filter on.
  defp tenant_filter(resource, tenant) do
    case Ash.Resource.Info.multitenancy_strategy(resource) do
      nil ->
        {:ok, nil}

      :context ->
        raise ArgumentError,
              "#{inspect(resource)} uses context multitenancy; pass " <>
                "[repo: ..., table: \"<tenant schema>.<table>\"] instead of the resource"

      :attribute when is_nil(tenant) ->
        if Ash.Resource.Info.multitenancy_global?(resource),
          do: {:ok, nil},
          else: {:error, :tenant_required}

      :attribute ->
        {:ok, tenant_column(resource, tenant)}
    end
  end

  defp tenant_column(resource, tenant) do
    name = Ash.Resource.Info.multitenancy_attribute(resource)
    attribute = Ash.Resource.Info.attribute(resource, name)
    {m, f, a} = Ash.Resource.Info.multitenancy_parse_attribute(resource)
    value = apply(m, f, [Ash.ToTenant.to_tenant(tenant, resource) | a])

    with {:ok, cast} <- Ash.Type.cast_input(attribute.type, value, attribute.constraints),
         {:ok, dumped} <- Ash.Type.dump_to_native(attribute.type, cast, attribute.constraints) do
      {to_string(attribute.source), dumped}
    else
      _ ->
        raise ArgumentError,
              "tenant #{inspect(tenant)} is not a valid #{inspect(name)} for #{inspect(resource)}"
    end
  end

  defp ended_versions?(scope) do
    %{rows: [[found?]]} =
      scope.repo.query!(
        "SELECT EXISTS (SELECT 1 FROM #{scope.table} WHERE #{scope.where})",
        scope.params
      )

    found?
  end

  # One DELETE per batch, each in its own transaction. The batch is
  # picked by the scope's predicate (served by the ended-versions index)
  # and deleted by primary key; rows another purge has locked are
  # skipped, so two purges running at once split the work.
  defp purge_batches(scope, batch_size, acc) do
    sql =
      "WITH batch AS (SELECT id, valid_at FROM #{scope.table} WHERE #{scope.where} " <>
        "LIMIT $#{length(scope.params) + 1} FOR UPDATE SKIP LOCKED) " <>
        "DELETE FROM #{scope.table} AS t USING batch " <>
        "WHERE t.id = batch.id AND t.valid_at = batch.valid_at"

    {:ok, %{num_rows: deleted}} =
      scope.repo.transaction(fn -> scope.repo.query!(sql, scope.params ++ [batch_size]) end)

    acc =
      if deleted > 0,
        do: %{deleted: acc.deleted + deleted, batches: acc.batches + 1},
        else: acc

    if deleted < batch_size,
      do: {:ok, acc},
      else: purge_batches(scope, batch_size, acc)
  end

  # ── erasure-as-event ──────────────────────────────────────────────────

  @doc """
  Erases ONE subject's raw rows in `region`: the tombstone
  (`:"retention.subject_erased"`, subject descriptor = the erased
  subject) is recorded FIRST, then the raw rows are deleted through the
  table machinery. Returns `{:ok, %{deleted: n}}`.

  `opts`: `:record_opts`, `:context` and `:residency_tag`, as for
  `purge_ended_before/3`.

  The honesty note: this is LOCAL retention. The source still holds its
  data; the next sync re-lands the subject's current state as NEW
  history — it never resurrects the erased instants.
  """
  @spec erase_subject(module(), module(), atom(), String.t(), keyword()) ::
          {:ok, %{deleted: non_neg_integer()}}
  def erase_subject(source_record, ledger, region, subject_external_id, opts \\ []) do
    record_tombstone(
      ledger,
      region,
      :"retention.subject_erased",
      subject_external_id,
      %{"subject" => subject_external_id, "region" => to_string(region)},
      opts
    )

    %{num_rows: deleted} =
      repo(source_record).query!(
        "DELETE FROM #{table(source_record)} WHERE region = $1 AND external_id = $2",
        [to_string(region), subject_external_id]
      )

    {:ok, %{deleted: deleted}}
  end

  # ── tombstones ────────────────────────────────────────────────────────

  @tombstone_kinds [:"retention.versions_purged", :"retention.subject_erased"]

  @doc "The tombstone event kinds."
  @spec tombstone_kinds() :: [atom()]
  def tombstone_kinds, do: @tombstone_kinds

  @doc """
  A tombstone's `record` input: `kind` (one of `tombstone_kinds/0`) about
  `subject_external_id` in `region`, carrying `data` — which must be
  structural facts only (table names, cutoffs, subject descriptors),
  never payloads.

  Options:

    * `:residency_tag` — default the region's name.
    * `:occurred_at` — default now.
    * `:context` — the row's `context` map (a host's ownership or
      attribution).
    * `:delivery_key` — makes recording the tombstone idempotent.

  Pure: no clock is read when `:occurred_at` is given, and nothing is
  written. Record it with the ledger's `record`.
  """
  @spec tombstone(atom(), atom(), String.t(), map(), keyword()) :: map()
  def tombstone(kind, region, subject_external_id, data, opts \\ [])
      when kind in @tombstone_kinds and is_atom(region) and is_binary(subject_external_id) and
             is_map(data) do
    %{
      event_kind: kind,
      region: region,
      residency_tag: Keyword.get(opts, :residency_tag, to_string(region)),
      subject_type: "retention",
      subject_external_id: subject_external_id,
      occurred_at: Keyword.get_lazy(opts, :occurred_at, &DateTime.utc_now/0),
      provenance: %{
        "mapping_name" => "retention",
        "mapping_version_hash" => "retention",
        "source_record_id" => nil
      },
      data: data
    }
    |> put_present(:context, opts[:context])
    |> put_present(:delivery_key, opts[:delivery_key])
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # The ledger's native answer to GDPR: a tombstone row records THAT a
  # purge/erasure happened, with structural facts only — table names,
  # cutoffs, the subject descriptor — never payloads.
  defp record_tombstone(ledger, region, kind, subject_external_id, data, opts) do
    kind
    |> tombstone(
      region,
      subject_external_id,
      data,
      Keyword.take(opts, [:context, :residency_tag])
    )
    |> ledger.record!(Keyword.get(opts, :record_opts, []))
  end

  # ── table names ───────────────────────────────────────────────────────

  @doc false
  # The validated parts of a table name: unqualified or `schema.table`,
  # plain identifiers only (they end up in SQL, where a table name cannot
  # be bound as a parameter).
  @spec table_parts!(term()) :: %{schema: String.t() | nil, name: String.t()}
  def table_parts!(table) when is_binary(table) do
    if Regex.match?(@table_re, table) do
      case String.split(table, ".") do
        [name] -> %{schema: nil, name: name}
        [schema, name] -> %{schema: schema, name: name}
      end
    else
      raise ArgumentError,
            "invalid table name #{inspect(table)}: expected an identifier matching " <>
              "[A-Za-z_][A-Za-z0-9_]*, optionally schema-qualified"
    end
  end

  def table_parts!(table) do
    raise ArgumentError, "invalid table name #{inspect(table)}: expected a string"
  end

  @doc false
  # `"schema"."relname"` / `"relname"`, quoted.
  @spec qualify(%{schema: String.t() | nil, name: String.t()}, String.t()) :: String.t()
  def qualify(%{schema: nil}, relname), do: quote_ident(relname)
  def qualify(%{schema: schema}, relname), do: quote_ident(schema) <> "." <> quote_ident(relname)

  @doc false
  @spec quote_ident(String.t()) :: String.t()
  def quote_ident(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  defp fetch_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_option, key}}
    end
  end
end
