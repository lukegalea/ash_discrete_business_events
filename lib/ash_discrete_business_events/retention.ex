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
  batch one short `DELETE`. The cutoff must be in the past. It never
  deletes an open-ended version, so the current version of every record
  stays however long ago the record was first seen and however long it
  has gone unchanged. A record whose last version was closed without a
  successor loses that version only once its end is before the cutoff.

  It is an operator job, scoped to one region and spanning every tenant
  of the table, as `erase_subject/5` spans tenants. Like erasure, it
  deletes with SQL through the resource's repo (neither is an Ash
  action, so no policy runs): a tombstone, `:"retention.versions_purged"`,
  is recorded first, then the rows are deleted. The tombstone is written
  before the first batch, so it means "a purge to this cutoff started",
  not that it finished. The `:source_record` resource macro declares the
  index the predicate uses (`<table>_ended_versions_index`, on `region`
  and `upper(valid_at)` where the period is bounded), so
  `mix ash.codegen` writes it into the host's migrations.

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

  ## What a purge loses

  Purged versions are gone, and reads show only what survived. The `:at`
  read at an instant before the cutoff returns the versions alive then
  that have not been purged, so a record whose version at that instant
  was purged is missing from the answer; `:history` starts at the
  record's oldest surviving version. `purged_before/3` reads the latest
  cutoff a purge started to, and `Mappings.Backfill` refuses a range
  that starts before it: a backfill cannot cover purged time. The ledger
  is not touched; the events already derived from purged versions stay.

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

  `source_record` is the SourceRecord resource; its repo, table and
  schema are read from it. The purge is an operator job: it spans every
  tenant of the table (as `erase_subject/5` does) and is scoped to one
  region. With context (schema-per-tenant) multitenancy each tenant has
  its own table; the purge deletes from the one the resource names (its
  `schema`, else the connection's search path), not from each tenant's.

  `cutoff` must not be in the future (`ArgumentError`): a cutoff a year
  ahead instead of a year back would delete every superseded version.

  Options:

    * `:ledger` — required; the ledger the tombstone is recorded in.
    * `:region` — required, an atom; only this region's versions are
      deleted (retention is region-scoped, §6), and the tombstone is
      recorded in it.
    * `:batch_size` — rows per batch, a positive integer, default
      #{@default_batch_size}. Each batch is one `DELETE` of at most
      `:batch_size` rows, so locks are held briefly; batches run until
      one deletes nothing. Call it outside a transaction, or the batches
      commit together with it.
    * `:record_opts`, `:context`, `:residency_tag` — how the tombstone
      is recorded (see "Tombstones in a host's ledger").

  When there is anything to delete, a `:"retention.versions_purged"`
  tombstone is recorded FIRST, carrying the table, the region and the
  cutoff (structural facts, never payloads); when there is nothing, no
  tombstone is recorded and nothing is deleted. A refused tombstone
  raises and deletes nothing. Because it is written before the first
  batch, the tombstone means "a purge to this cutoff started", not that
  it completed: a purge that stops part way leaves it, and running the
  purge again deletes the rest. `purged_before/3` reads it back, and
  `Mappings.Backfill` refuses a range that starts before it.

  Deletion is SQL through the repo, as for `erase_subject/5`: no Ash
  action and no policy runs, so call it from trusted code (a scheduled
  job), never on behalf of a user.
  """
  @spec purge_ended_before(module(), DateTime.t(), keyword()) ::
          {:ok, %{deleted: non_neg_integer(), batches: non_neg_integer()}}
          | {:error, {:missing_option, atom()}}
  def purge_ended_before(source_record, %DateTime{} = cutoff, opts)
      when is_atom(source_record) and is_list(opts) do
    past!(cutoff)
    batch_size = batch_size!(opts)

    with {:ok, ledger} <- fetch_opt(opts, :ledger),
         {:ok, region} <- fetch_opt(opts, :region),
         :ok <- region!(region) do
      scope = %{
        repo: repo(source_record),
        table: qualified_table(source_record),
        params: [to_string(region), cutoff]
      }

      if ended_versions?(scope) do
        record_tombstone(
          ledger,
          region,
          :"retention.versions_purged",
          table(source_record),
          %{
            "table" => table(source_record),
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

  def purge_ended_before(_source_record, cutoff, opts) when is_list(opts) do
    raise ArgumentError, "the cutoff must be a DateTime, got: #{inspect(cutoff)}"
  end

  defp past!(cutoff) do
    if DateTime.after?(cutoff, DateTime.utc_now()) do
      raise ArgumentError,
            "the cutoff must not be in the future, got: #{DateTime.to_iso8601(cutoff)}"
    end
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

  # `$1` is the region, `$2` the cutoff.
  @ended_where "region = $1 AND NOT upper_inf(valid_at) AND upper(valid_at) < $2"

  defp ended_versions?(scope) do
    %{rows: [[found?]]} =
      scope.repo.query!(
        "SELECT EXISTS (SELECT 1 FROM #{scope.table} WHERE #{@ended_where})",
        scope.params
      )

    found?
  end

  # One DELETE per batch: the batch is picked by the predicate (served by
  # the ended-versions index) and deleted by primary key. The loop ends
  # when a batch deletes nothing. It is bounded: the cutoff is in the
  # past, and only a version that has already ended matches, so new rows
  # match only when a landing closes a version before the cutoff (an
  # observation dated before it).
  defp purge_batches(scope, batch_size, acc) do
    sql =
      "DELETE FROM #{scope.table} AS t USING (SELECT id, valid_at FROM #{scope.table} " <>
        "WHERE #{@ended_where} LIMIT $3) AS batch " <>
        "WHERE t.id = batch.id AND t.valid_at = batch.valid_at"

    case scope.repo.query!(sql, scope.params ++ [batch_size]) do
      %{num_rows: 0} ->
        {:ok, acc}

      %{num_rows: deleted} ->
        purge_batches(scope, batch_size, %{
          deleted: acc.deleted + deleted,
          batches: acc.batches + 1
        })
    end
  end

  @doc """
  The latest cutoff a purge of `source_record`'s table in `region` was
  started to, read from `ledger`'s `:"retention.versions_purged"`
  tombstones; `nil` when there was none. Versions that ended before it
  may be gone, so the raw history before it is incomplete (see "What a
  purge loses").

  Read with SQL across the ledger's tenants, as the purge spans them.
  """
  @spec purged_before(module(), module(), atom()) :: DateTime.t() | nil
  def purged_before(source_record, ledger, region) when is_atom(region) do
    %{rows: [[cutoff]]} =
      repo(ledger).query!(
        "SELECT max((data->>'ended_before')::timestamptz) FROM #{qualified_table(ledger)} " <>
          "WHERE region = $1 AND action = $2 AND subject_external_id = $3",
        [to_string(region), "retention.versions_purged", table(source_record)]
      )

    cutoff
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
        "DELETE FROM #{qualified_table(source_record)} WHERE region = $1 AND external_id = $2",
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

  # The resource's table, quoted, and schema-qualified when the resource
  # names a schema: the one way this module names a table in SQL.
  defp qualified_table(resource) do
    case AshPostgres.DataLayer.Info.schema(resource) do
      nil -> quote_ident(table(resource))
      schema -> quote_ident(schema) <> "." <> quote_ident(table(resource))
    end
  end

  defp quote_ident(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  defp fetch_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_option, key}}
    end
  end
end
