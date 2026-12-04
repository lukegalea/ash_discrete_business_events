# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Retention do
  @moduledoc """
  Retention & GDPR for the raw layer (design §9 risk 5) — explicitly
  scoped to the raw payloads; ADR 0024's platform-wide erasure is NOT
  resolved here.

  ## The partition strategy

  The raw table is RANGE-partitioned by `fetched_at` (the observation
  instant — §1.3's period basis), monthly (ash_postgres codegen does not
  model partitioning, so the partitioning is migration-owned; see
  `AshDiscreteBusinessEvents.Retention.Migration` for the helper that
  converts the codegen-created plain table). A DEFAULT partition catches
  everything not yet sliced. The identity (`source`, `stream`,
  `external_id`, `region`, no two overlapping `valid_at`) is enforced by
  an exclusion constraint WITHIN each partition — month partitions and
  the DEFAULT alike; cross-month overlaps are precluded operationally:
  periods are `[fetched_at, next observation)` and backdated landings are
  refused.

  ### Keeping the months sliced

  `ensure_partitions!/3` is the function hosts schedule: it ensures the
  current month and the next `months_ahead`, each with the identity
  exclusion, and the DEFAULT's exclusion; idempotent, one transaction.
  It takes a transaction-level advisory lock keyed on the table
  (`pg_advisory_xact_lock`) before it looks at any month, so two nodes
  that run the schedule at once serialize: the second waits for the
  first to commit, then finds the months created. `ensure_partition!`
  takes the same lock.

  `ensure_partition!/3` does one month — and when rows of that month
  already sit in the DEFAULT partition (a month nobody sliced in time)
  it MOVES them into the new partition rather than failing, which is
  what a plain `CREATE TABLE … PARTITION OF` cannot do. The
  `ensure_partition!/2` form takes a SourceRecord resource.

  A host's Oban cron worker:

      defmodule MyApp.Workers.EnsureRawPartitions do
        use Oban.Worker, queue: :maintenance, max_attempts: 3

        @impl Oban.Worker
        def perform(_job) do
          AshDiscreteBusinessEvents.Retention.ensure_partitions!(
            MyApp.Repo,
            "source_records",
            months_ahead: 3
          )

          :ok
        end
      end

      # config/config.exs
      config :my_app, Oban,
        plugins: [
          {Oban.Plugins.Cron,
           crontab: [{"0 3 * * *", MyApp.Workers.EnsureRawPartitions}]}
        ]

  ## Drop-partition purge — an explicit, audited operator action

  `purge_before/3` drops whole monthly partitions older than the
  threshold. It requires `confirmed: true` (and a region, for the
  tombstone), counts the rows first, drops, and records ONE ledger
  tombstone per partition — `:"retention.partition_purged"`, carrying
  STRUCTURAL facts only (partition name, row count) — never payloads.
  The DEFAULT partition is never dropped (mixed data; purge it by
  erasure or by manual operation, consciously).

  ## Erasure-as-event

  `erase_subject/4` records the tombstone FIRST —
  `:"retention.subject_erased"`, subject descriptor = the erased
  subject — then deletes the subject's raw rows through the table
  machinery. The ledger's canonical payloads stay: they are
  PII-minimal by design (BIZEV-5's mapping rules — structural facts
  only), and the tombstone is the ledger's native answer to GDPR.

  ## Tombstones in a host's ledger

  `tombstone/5` is the tombstone's shape as data — the record input
  `purge_before/3` and `erase_subject/5` write — so a host whose erasure
  is not this module's (a crypto-shred, say) records the same fact in the
  same vocabulary. Both actions take `:record_opts` (passed to the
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

  alias AshDiscreteBusinessEvents.Retention.Migration

  # The per-partition identity exclusion (§1.3's identity, enforced
  # within each partition).
  @identity_exclusion "EXCLUDE USING gist (source WITH =, stream WITH =, external_id WITH =, region WITH =, valid_at WITH &&)"
  @exclusion_suffix "_identity_excl"

  @table_re ~r/\A[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?\z/
  @month_re ~r/\A(\d{4})-(\d{2})\z/

  @partition_prefix_re ~r/^(.+)_(\d{4})_(\d{2})$/

  # ── the partition machinery ───────────────────────────────────────────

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

  @doc """
  Ensures the rolling window of monthly partitions of `table` exists:
  the month of `today` and the `months_ahead` months after it, each with
  the per-partition identity exclusion, and the DEFAULT partition carries
  the equivalent exclusion too. Idempotent — safe to run on every
  deploy and on a schedule.

  Options:

    * `:months_ahead` — required, a non-negative integer.
    * `:today` — a `Date`, default `Date.utc_today/0` (for tests; the
      window is UTC months, matching the partition bounds).

  Returns one entry per month, oldest first:
  `%{partition: "source_records_2026_10", created?: true,
  moved_from_default: 0}` — `created?` is whether this call created the
  partition, `moved_from_default` the rows it moved into it out of the
  DEFAULT partition (see `ensure_partition!/3`). The whole call is one
  transaction: on error nothing is created or moved. It holds a
  transaction-level advisory lock keyed on the table, so concurrent
  calls for one table (two cron nodes) run one after the other.

  A plain function: schedule it yourself (the moduledoc shows an Oban
  cron worker; Oban is not a dependency of this package).

  `table` is validated (`[A-Za-z_][A-Za-z0-9_]*`, optionally
  schema-qualified) and quoted; anything else raises `ArgumentError`.
  """
  @spec ensure_partitions!(module(), String.t(), keyword()) :: [
          %{
            partition: String.t(),
            created?: boolean(),
            moved_from_default: non_neg_integer()
          }
        ]
  def ensure_partitions!(repo, table, opts) do
    months_ahead = Keyword.get(opts, :months_ahead)

    unless is_integer(months_ahead) and months_ahead >= 0 do
      raise ArgumentError,
            ":months_ahead is required and must be a non-negative integer, " <>
              "got: #{inspect(months_ahead)}"
    end

    _ = table_parts!(table)
    first = opts |> Keyword.get_lazy(:today, &Date.utc_today/0) |> Date.beginning_of_month()

    months =
      Enum.scan(1..months_ahead//1, first, fn _, month -> next_month(month) end)
      |> then(&[first | &1])

    {:ok, entries} =
      repo.transaction(fn ->
        entries = Enum.map(months, &ensure_month!(repo, table, &1))
        ensure_default_exclusion!(repo, table)
        entries
      end)

    entries
  end

  @doc """
  Ensures the explicit monthly partition of `table` for `month`
  (`~D[2026-10-01]`, any day of the month, or `"2026-10"`) exists and
  carries the identity exclusion. Idempotent. Returns
  `%{partition: name, created?: boolean, moved_from_default: count}`.

  When the DEFAULT partition already holds rows of that month, Postgres
  refuses a plain `CREATE TABLE … PARTITION OF`; this function moves
  them instead — in one transaction it builds the month standalone,
  moves the DEFAULT's rows of that range into it (ids, periods and
  payloads unchanged, so they read back through the resource as before),
  attaches it and adds the exclusion. If the exclusion rejects the moved
  rows (DEFAULT had none, so overlapping periods of one identity could
  have landed there), the transaction rolls back and the error is raised.

  Does not touch the DEFAULT partition's own exclusion; use
  `ensure_partitions!/3` (or `Retention.Migration.default_exclusion/1`)
  for that.
  """
  @spec ensure_partition!(module(), String.t(), String.t() | Date.t()) :: %{
          partition: String.t(),
          created?: boolean(),
          moved_from_default: non_neg_integer()
        }
  def ensure_partition!(repo, table, month) do
    {:ok, entry} = repo.transaction(fn -> ensure_month!(repo, table, month) end)
    entry
  end

  @doc """
  `ensure_partition!/3` for a SourceRecord resource's own repo and table.
  Ensures an explicit monthly partition exists for `month`
  (`~D[2026-10-01]`, any day, or `"2026-10"`) and carries the identity
  exclusion. Idempotent; returns `:ok`. The DEFAULT partition already
  exists and needs no ensuring.
  """
  @spec ensure_partition!(module(), String.t() | Date.t()) :: :ok
  def ensure_partition!(source_record, month) do
    _ = ensure_partition!(repo(source_record), table(source_record), month)
    :ok
  end

  # ── drop-partition purge (the audited operator action) ────────────────

  @doc """
  Drops whole monthly partitions whose period ends at or before
  `before`, recording one ledger tombstone per dropped partition.

  Options (all required unless noted):

    * `:before` — the retention threshold; partitions ending at/before
      it are dropped (a partition `[from, to)` is droppable when
      `to <= before`).
    * `:region` — the tombstone's region (retention is region-scoped, §6).
    * `:confirmed` — MUST be `true`: this is a destructive, explicit
      operator action; the default (nil) refuses.
    * `:record_opts`, `:context`, `:residency_tag` — optional; how the
      tombstones are recorded (see "Tombstones in a host's ledger").

  Returns `{:ok, %{dropped: [partition names], rows: total dropped,
  tombstones: n}}`. The DEFAULT partition is never dropped.
  """
  @spec purge_before(module(), module(), keyword()) ::
          {:ok, %{dropped: [String.t()], rows: non_neg_integer(), tombstones: non_neg_integer()}}
          | {:error, :unconfirmed | {:missing_option, atom()}}
  def purge_before(source_record, ledger, opts) do
    if is_list(opts) and Keyword.get(opts, :confirmed) == true do
      purge_before_confirmed(source_record, ledger, opts)
    else
      {:error, :unconfirmed}
    end
  end

  defp purge_before_confirmed(source_record, ledger, opts) do
    with {:ok, before} <- fetch_opt(opts, :before),
         {:ok, region} <- fetch_opt(opts, :region) do
      source_record
      |> droppable_partitions(before)
      |> Enum.reduce({:ok, %{dropped: [], rows: 0, tombstones: 0}}, fn partition, acc ->
        {:ok, %{dropped: dropped, rows: rows, tombstones: tombstones}} = acc
        count = partition_rows(source_record, partition)

        drop_partition(source_record, partition)

        record_tombstone(
          ledger,
          region,
          :"retention.partition_purged",
          partition_name(partition),
          %{
            "partition" => partition_name(partition),
            "rows" => count
          },
          opts
        )

        {:ok,
         %{
           dropped: dropped ++ [partition_name(partition)],
           rows: rows + count,
           tombstones: tombstones + 1
         }}
      end)
    end
  end

  @doc "The droppable monthly partitions: explicit (not DEFAULT) partitions ending at/before `before`."
  @spec droppable_partitions(module(), DateTime.t()) :: [String.t()]
  def droppable_partitions(source_record, before) do
    source_record
    |> partition_tables()
    |> Enum.filter(fn name ->
      case partition_month(name) do
        nil -> false
        month -> Date.compare(next_month(month), DateTime.to_date(before)) != :gt
      end
    end)
  end

  defp partition_tables(source_record) do
    repo = repo(source_record)
    table = table(source_record)

    %{rows: rows} =
      repo.query!(
        "SELECT c.relname FROM pg_class c " <>
          "JOIN pg_inherits i ON c.oid = i.inhrelid " <>
          "JOIN pg_class p ON p.oid = i.inhparent " <>
          "WHERE p.relname = $1",
        [table]
      )

    Enum.map(rows, fn [name] -> name end)
  end

  defp partition_rows(source_record, partition) do
    %{rows: [[count]]} = repo(source_record).query!("SELECT count(*) FROM #{partition}")
    count
  end

  defp drop_partition(source_record, partition) do
    repo(source_record).query!("DROP TABLE #{partition}")
    :ok
  end

  # ── erasure-as-event ──────────────────────────────────────────────────

  @doc """
  Erases ONE subject's raw rows in `region`: the tombstone
  (`:"retention.subject_erased"`, subject descriptor = the erased
  subject) is recorded FIRST, then the raw rows are deleted through the
  table machinery. Returns `{:ok, %{deleted: n}}`.

  `opts`: `:record_opts`, `:context` and `:residency_tag`, as for
  `purge_before/3`.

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

  @tombstone_kinds [:"retention.partition_purged", :"retention.subject_erased"]

  @doc "The tombstone event kinds."
  @spec tombstone_kinds() :: [atom()]
  def tombstone_kinds, do: @tombstone_kinds

  @doc """
  A tombstone's `record` input: `kind` (one of `tombstone_kinds/0`) about
  `subject_external_id` in `region`, carrying `data` — which must be
  structural facts only (partition names, row counts, subject
  descriptors), never payloads.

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
  # purge/erasure happened, with structural facts only — partition
  # names, row counts, the subject descriptor — never payloads.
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

  # ── partition naming/bounds/catalog ───────────────────────────────────

  # Postgres truncates identifiers longer than this SILENTLY, which would
  # make every catalog check on a derived name miss — so a derived name
  # that does not fit is refused instead.
  @max_identifier_bytes 63

  @doc false
  # The validated parts of a table name: unqualified or `schema.table`,
  # plain identifiers only (these end up in DDL, which cannot be bound as
  # parameters).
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
  # `"schema"."relname"` / `"relname"`, quoted, for a relation living next
  # to `parts`' table (same schema).
  @spec qualify(%{schema: String.t() | nil, name: String.t()}, String.t()) :: String.t()
  def qualify(%{schema: nil}, relname), do: quote_ident(relname)
  def qualify(%{schema: schema}, relname), do: quote_ident(schema) <> "." <> quote_ident(relname)

  @doc false
  @spec quote_ident(String.t()) :: String.t()
  def quote_ident(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  @doc false
  # A relation/constraint name derived from the table's: refused when it
  # would not fit Postgres' identifier limit.
  @spec derived_name!(String.t()) :: String.t()
  def derived_name!(name) do
    if byte_size(name) > @max_identifier_bytes do
      raise ArgumentError,
            "derived name #{inspect(name)} exceeds Postgres' #{@max_identifier_bytes}-byte " <>
              "identifier limit; use a shorter table name"
    end

    name
  end

  @doc false
  @spec identity_exclusion() :: String.t()
  def identity_exclusion, do: @identity_exclusion

  @doc false
  @spec identity_exclusion_name(String.t()) :: String.t()
  def identity_exclusion_name(relname), do: derived_name!(relname <> @exclusion_suffix)

  @doc false
  # A month's partition: its (unqualified and quoted-qualified) name, its
  # identity exclusion's name, and its bounds as explicit-UTC literals
  # (`lower`/`upper`, and the `for_values` clause built from them).
  @spec month_partition!(String.t(), String.t() | Date.t()) :: %{
          name: String.t(),
          qualified: String.t(),
          exclusion: String.t(),
          first: Date.t(),
          lower: String.t(),
          upper: String.t(),
          for_values: String.t()
        }
  def month_partition!(table, month) do
    parts = table_parts!(table)
    first = parse_month!(month)
    suffix = "#{first.year}_#{String.pad_leading(Integer.to_string(first.month), 2, "0")}"
    name = derived_name!(parts.name <> "_" <> suffix)
    lower = utc_bound(first)
    upper = utc_bound(next_month(first))

    %{
      name: name,
      qualified: qualify(parts, name),
      exclusion: identity_exclusion_name(name),
      first: first,
      lower: lower,
      upper: upper,
      for_values: "FOR VALUES FROM (#{lower}) TO (#{upper})"
    }
  end

  # Explicit UTC, whatever the session's TimeZone (a timestamptz literal
  # without an offset would be read in the session zone).
  defp utc_bound(%Date{} = date), do: "'#{Date.to_iso8601(date)} 00:00:00+00'"

  defp parse_month!(%Date{} = date), do: Date.beginning_of_month(date)

  defp parse_month!(month) when is_binary(month) do
    with [_, year, mon] <- Regex.run(@month_re, month),
         {:ok, first} <- Date.new(String.to_integer(year), String.to_integer(mon), 1) do
      first
    else
      _ -> raise ArgumentError, "invalid month #{inspect(month)}: expected \"YYYY-MM\" or a Date"
    end
  end

  defp parse_month!(month) do
    raise ArgumentError, "invalid month #{inspect(month)}: expected \"YYYY-MM\" or a Date"
  end

  defp next_month(%Date{year: y, month: 12}), do: Date.new!(y + 1, 1, 1)
  defp next_month(%Date{year: y, month: m}), do: Date.new!(y, m + 1, 1)

  defp partition_month(name) do
    case Regex.run(@partition_prefix_re, name) do
      [_, _prefix, y, m] -> Date.new!(String.to_integer(y), String.to_integer(m), 1)
      _ -> nil
    end
  end

  defp partition_name(partition), do: partition

  # ── the runtime catalog machinery ─────────────────────────────────────
  #
  # Every "does it exist already?" is a catalog lookup (pg_class,
  # pg_inherits, pg_partitioned_table, pg_constraint) — never a rescued
  # error, so a real failure (a lock timeout, a violated exclusion while
  # moving rows, a permission) surfaces instead of passing for
  # idempotence.

  defp ensure_month!(repo, table, month) do
    parts = table_parts!(table)
    part = month_partition!(table, month)
    parent = qualify(parts, parts.name)
    parent_oid = partitioned_oid!(repo, table, parent)
    lock_maintenance!(repo, parent_oid)
    child_oid = regclass_oid(repo, part.qualified)

    {created?, moved} =
      cond do
        child_oid == nil ->
          {true, create_month!(repo, parent, parent_oid, part)}

        attached?(repo, child_oid, parent_oid) ->
          {false, 0}

        true ->
          raise ArgumentError,
                "relation #{part.qualified} exists but is not a partition of #{parent}"
      end

    ensure_exclusion!(repo, part.qualified, part.exclusion)
    %{partition: part.name, created?: created?, moved_from_default: moved}
  end

  # Two nodes running the schedule at once would both find a month
  # missing and race to create it (and to move DEFAULT's rows). A
  # transaction-level advisory lock keyed on the table serializes them:
  # the second waits for the first's transaction, then finds the month
  # created. Re-taking it within one transaction (every month of
  # `ensure_partitions!/3`) only stacks; the commit or rollback releases it.
  defp lock_maintenance!(repo, parent_oid) do
    repo.query!("SELECT pg_advisory_xact_lock($1)", [maintenance_lock_key(parent_oid)])
    :ok
  end

  @doc false
  # The advisory lock key of a partitioned table's maintenance: the first
  # 64 bits of SHA-256 over a fixed namespace and the table's oid, so
  # every spelling of the table's name takes the same lock.
  @spec maintenance_lock_key(non_neg_integer()) :: integer()
  def maintenance_lock_key(table_oid) when is_integer(table_oid) do
    <<key::signed-64, _rest::binary>> =
      :crypto.hash(
        :sha256,
        "ash_discrete_business_events.partitions:" <> Integer.to_string(table_oid)
      )

    key
  end

  # Creating the month while DEFAULT already holds rows of it: Postgres
  # refuses `CREATE TABLE … PARTITION OF … FOR VALUES …` (and a plain
  # ATTACH) when the DEFAULT partition contains rows the new partition
  # would own — its updated partition constraint would be violated. So the
  # month is built standalone, the DEFAULT's rows of that range are
  # moved into it with ONE data-modifying CTE (DELETE … RETURNING feeding
  # the INSERT: no row can be lost or duplicated between the two), and the
  # finished table is ATTACHed — the attach-time scan of DEFAULT then
  # finds nothing in range. DEFAULT is locked ACCESS EXCLUSIVE first (what
  # ATTACH would take anyway, here taken up front so no lock upgrade can
  # deadlock and no landing can slip a row into the range mid-move). The
  # caller's transaction makes the whole thing atomic: any failure
  # (including the exclusion rejecting rows that DEFAULT, which had no
  # exclusion, let overlap) rolls the new table and the move back.
  defp create_month!(repo, parent, parent_oid, part) do
    default = default_partition(repo, parent_oid)
    if default, do: repo.query!("LOCK TABLE #{default} IN ACCESS EXCLUSIVE MODE")

    # No INCLUDING IDENTITY: an attached partition takes its identity
    # columns from the parent and cannot carry its own.
    repo.query!(
      "CREATE TABLE #{part.qualified} (LIKE #{parent} " <>
        "INCLUDING DEFAULTS INCLUDING GENERATED INCLUDING STORAGE INCLUDING COMMENTS)"
    )

    moved = if default, do: move_from_default!(repo, parent_oid, default, part), else: 0

    repo.query!("ALTER TABLE #{parent} ATTACH PARTITION #{part.qualified} #{part.for_values}")
    moved
  end

  # The column list is read from the catalog (the parent's non-dropped,
  # non-generated columns): it survives columns a host adds to the
  # resource, and excludes generated columns, which cannot be inserted.
  defp move_from_default!(repo, parent_oid, default, part) do
    %{rows: [[columns]]} =
      repo.query!(
        "SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) FROM pg_attribute " <>
          "WHERE attrelid = $1 AND attnum > 0 AND NOT attisdropped AND attgenerated = ''",
        [parent_oid]
      )

    %{num_rows: moved} =
      repo.query!(
        "WITH moved AS (DELETE FROM #{default} " <>
          "WHERE fetched_at >= #{part.lower} AND fetched_at < #{part.upper} RETURNING #{columns}) " <>
          "INSERT INTO #{part.qualified} (#{columns}) SELECT #{columns} FROM moved"
      )

    moved
  end

  # The identity is per partition: the same source/stream/external_id/region
  # cannot hold two overlapping periods WITHIN a partition. (Cross-month
  # overlaps are precluded operationally — periods are sequential and
  # backdated landings are refused.)
  defp ensure_exclusion!(repo, qualified, constraint) do
    relation_oid = regclass_oid(repo, qualified)

    %{rows: rows} =
      repo.query!("SELECT 1 FROM pg_constraint WHERE conrelid = $1 AND conname = $2", [
        relation_oid,
        constraint
      ])

    if rows == [] do
      repo.query!(
        "ALTER TABLE #{qualified} ADD CONSTRAINT #{quote_ident(constraint)} #{@identity_exclusion}"
      )
    end

    :ok
  end

  defp ensure_default_exclusion!(repo, table) do
    parts = table_parts!(table)
    parent_oid = partitioned_oid!(repo, table, qualify(parts, parts.name))

    # The guarded SQL is the migration helper's: one definition of the
    # DEFAULT's exclusion, whether a migration or the scheduler adds it.
    if default_partition(repo, parent_oid) do
      Enum.each(Migration.default_exclusion_sql(table), &repo.query!/1)
    end

    :ok
  end

  defp partitioned_oid!(repo, table, parent) do
    case repo.query!(
           "SELECT oid, pg_get_partkeydef(oid) FROM pg_class WHERE oid = to_regclass($1)",
           [
             parent
           ]
         ) do
      %{rows: []} ->
        raise ArgumentError, "table #{inspect(table)} does not exist"

      %{rows: [[oid, "RANGE (fetched_at)"]]} ->
        oid

      %{rows: [[_oid, _other]]} ->
        raise ArgumentError, "table #{inspect(table)} is not RANGE-partitioned by (fetched_at)"
    end
  end

  defp regclass_oid(repo, qualified) do
    %{rows: [[oid]]} = repo.query!("SELECT to_regclass($1)::oid", [qualified])
    oid
  end

  defp attached?(repo, child_oid, parent_oid) do
    %{rows: [[attached]]} =
      repo.query!(
        "SELECT EXISTS (SELECT 1 FROM pg_inherits WHERE inhrelid = $1 AND inhparent = $2)",
        [child_oid, parent_oid]
      )

    attached
  end

  # The DEFAULT partition's (quoted, schema-qualified when needed) name,
  # or nil when the table has none.
  defp default_partition(repo, parent_oid) do
    case repo.query!("SELECT partdefid FROM pg_partitioned_table WHERE partrelid = $1", [
           parent_oid
         ]) do
      %{rows: [[oid]]} when oid != 0 ->
        %{rows: [[name]]} = repo.query!("SELECT $1::oid::regclass::text", [oid])
        name

      _ ->
        nil
    end
  end

  defp fetch_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_option, key}}
    end
  end
end
