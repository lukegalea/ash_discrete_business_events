# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Retention.Migration do
  @moduledoc """
  The migration helper that RANGE-partitions a SourceRecord table by
  month on `fetched_at` — the shape `AshDiscreteBusinessEvents.Retention`
  maintains — without the host hand-copying the resource's column list
  into a partition migration.

  ## Usage

  Run the codegen migration first (`mix ash.codegen`, then the generated
  migration creates the plain table from the resource), then write a
  migration of your own whose statements are the SQL this module
  returns, copied in (see "Copy the SQL into the migration" below). Print
  it once, from `iex -S mix` in the host:

      "source_records"
      |> AshDiscreteBusinessEvents.Retention.Migration.partition_by_month_sql(
        months: ["2026-10", "2026-11", "2026-12"]
      )
      |> Enum.each(&IO.puts(&1 <> "\\n"))

  and paste each statement into an `execute/1`:

      defmodule MyApp.Repo.Migrations.PartitionSourceRecords do
        use Ecto.Migration

        # SQL copied from Retention.Migration.partition_by_month_sql/2;
        # do not regenerate it.
        def up do
          execute(~S\"""
          DO $do$
          BEGIN
            IF to_regclass('"source_records"') IS NULL THEN
          …
          $do$
          \""")

          execute(~S\"""
          LOCK TABLE "source_records" IN ACCESS EXCLUSIVE MODE
          \""")

          # … every statement it printed, in order
        end

        # Irreversible by design — see "down" below.
        def down, do: raise(Ecto.MigrationError, "partitioning is not reversible")
      end

  Afterwards schedule `AshDiscreteBusinessEvents.Retention.ensure_partitions!/3`
  so the months keep being sliced ahead of the data.

  A database that is ALREADY partitioned (a host that copied the old
  hand-written migration) does not need `partition_by_month_sql/2`; it
  needs only `default_exclusion_sql/1`, which adds the DEFAULT
  partition's identity exclusion if it is missing (see "The identity
  exclusion" below), with `drop_default_exclusion_sql/1` as its `down`.

  ## Copy the SQL into the migration

  A migration is history: it has to do the same thing on a database
  created years from now as it did the day it ran. A migration that
  CALLS this module runs whatever SQL the package version installed at
  that later time returns: a fix, a renamed constraint or a new step
  changes what the old migration does, and a removed function stops it
  compiling. So copy the statements the `*_sql` functions return into
  the migration, and leave the package out of it. The `execute/1`
  wrappers (`partition_by_month/2`, `default_exclusion/1`,
  `drop_default_exclusion/1`) run the same statements, for a console, a
  script or a one-off task, or a migration you are only trying out.

  ## Why codegen does not write the partitioning

  `mix ash.codegen` creates the table and its keys from the resource,
  and Postgres refuses both keys on a table partitioned by `fetched_at`:
  the temporal primary key `(id, valid_at WITHOUT OVERLAPS)` and the
  identity exclusion must include every partition column, compared with
  equality, and `fetched_at` is neither. Making it part of the resource's
  primary key would change every read by primary key, and comparing it
  with equality in the identity would let one record hold overlapping
  periods. Postgres cannot partition an existing table in place either,
  so the conversion copies the rows into a partitioned twin (below).

  ## What `partition_by_month/2` does

  Inside the host's migration transaction, for a plain table `T`:

    1. checks that `T` exists and is a plain table, then takes
       `LOCK TABLE T IN ACCESS EXCLUSIVE MODE` before anything reads its
       rows: without it, a landing committed during the conversion could
       go into `T` after the copy and be dropped with it. With it, every
       reader and writer of `T` waits for the migration's transaction to
       end;
    2. creates `T_new` with
       `CREATE TABLE … (LIKE T INCLUDING DEFAULTS INCLUDING GENERATED
       INCLUDING IDENTITY INCLUDING STORAGE INCLUDING COMMENTS)
       PARTITION BY RANGE (fetched_at)` — the columns, types, defaults and
       order are whatever the codegen migration produced, read by
       Postgres, so a column added to the resource later is carried too;
    3. creates the DEFAULT partition `T_default` and a partition
       `T_YYYY_MM` for each `:months` entry;
    4. copies every existing row over (an explicit column list read from
       the catalog, generated columns excluded); rows route to their
       month partition, or to DEFAULT;
    5. adds the primary key
       `(id, fetched_at, valid_at WITHOUT OVERLAPS)` — the partition key
       joins the key — and the identity exclusion on DEFAULT and every
       month partition;
    6. drops `T`, renames `T_new` to `T`, and renames the primary key
       constraint (and its index) to `T_pkey`. The temporary name keeps
       the old table's `T_pkey` and identity index from colliding while
       both tables exist.

  The lock only holds inside a transaction: run it from a migration that
  keeps Ecto's DDL transaction (no `@disable_ddl_transaction`). Outside a
  transaction Postgres refuses `LOCK TABLE`, so the conversion fails
  before it copies anything.

  Options:

    * `:months` — a list of `"YYYY-MM"` strings (or `Date`s) whose
      partitions are created up front. Default `[]`: every existing row
      lands in DEFAULT, and `Retention.ensure_partitions!/3` slices the
      months afterwards (moving the rows out of DEFAULT as it goes).

  `table` is validated (`[A-Za-z_][A-Za-z0-9_]*`, optionally
  schema-qualified) and quoted; anything else raises `ArgumentError`, as
  does a derived name that would exceed Postgres' 63-byte identifier
  limit (Postgres would silently truncate it).

  ## Limits — read before using

    * **Codegen does not model partitioning.** `mix ash.codegen` still
      believes the table is the plain one it created. A LATER codegen
      migration that re-creates the primary key or the identity on the
      parent — or drops and re-creates the table — will FAIL on the
      partitioned table (a primary key must include the partition key;
      an exclusion constraint cannot be created across partitions).
      Review every generated migration that touches `source_records`
      after partitioning; adding a column, which is `ALTER TABLE … ADD
      COLUMN` on the parent, propagates to the partitions and is fine.
    * **The identity exclusion is per partition.** Postgres cannot
      enforce an exclusion constraint across partitions. The same
      `source`/`stream`/`external_id`/`region` cannot hold two
      overlapping periods WITHIN a month; cross-month overlaps are
      precluded by how landing works (periods are
      `[fetched_at, next observation)`, backdated landings are refused).
    * **Only the primary key and the identity exclusion are recreated.**
      Other indexes, triggers, grants and foreign keys on the plain table
      (none of which codegen creates for a SourceRecord) die with it and
      are the host's to recreate on the parent; a foreign key REFERENCING
      the table makes the `DROP TABLE` fail and so aborts the migration
      cleanly.
    * **It rewrites the table** under an `ACCESS EXCLUSIVE` lock, taken
      first and held to the end of the migration's transaction: reads
      and writes of the table wait for it. Plan it as a maintenance
      window for a large table; there is no online variant here.
    * **`down` is the host's to write** (or the migration is
      irreversible): reversing means copying the rows back into a plain
      table and re-adding the codegen constraints, which only the host
      knows the target shape of.

  ## The identity exclusion

  `EXCLUDE USING gist (source WITH =, stream WITH =, external_id WITH =,
  region WITH =, valid_at WITH &&)`, named `<partition>_identity_excl`.
  Older partitioned databases carry it on the month partitions only; the
  DEFAULT partition (where an unsliced month's landings go) was left
  without, so two overlapping periods of one identity could coexist
  there. `default_exclusion/1` adds it. The SQL is guarded by a catalog
  check (the constraint is added only when absent), so a re-run is safe.
  Adding it validates the rows already in DEFAULT: if an overlap already
  exists there the migration fails and names it, rather than leaving the
  hole open.

  ## Pure SQL

  `partition_by_month_sql/2`, `default_exclusion_sql/1` and
  `drop_default_exclusion_sql/1` return the statements as lists of
  strings, to copy into a migration (see "Copy the SQL into the
  migration"), inspect, or run through a repo's `query!/1` (a test, a
  console, a non-Ecto migration tool); `partition_by_month/2`,
  `default_exclusion/1` and `drop_default_exclusion/1` are the
  `Ecto.Migration.execute/1` wrappers.
  """

  alias AshDiscreteBusinessEvents.Retention

  @doc """
  Partitions the plain table `table` by month on `fetched_at`, from inside
  an Ecto migration. See the moduledoc for the steps, options and limits.
  """
  @spec partition_by_month(String.t(), keyword()) :: :ok
  def partition_by_month(table, opts \\ []) do
    table |> partition_by_month_sql(opts) |> Enum.each(&Ecto.Migration.execute/1)
  end

  @doc """
  Adds the identity exclusion to the DEFAULT partition of the already
  partitioned `table`, from inside an Ecto migration; idempotent. See
  the moduledoc.
  """
  @spec default_exclusion(String.t()) :: :ok
  def default_exclusion(table) do
    table |> default_exclusion_sql() |> Enum.each(&Ecto.Migration.execute/1)
  end

  @doc """
  Drops the DEFAULT partition's identity exclusion that
  `default_exclusion/1` adds, from inside an Ecto migration: the `down`
  of a migration whose `up` added it. Idempotent. Copy
  `drop_default_exclusion_sql/1` into the migration rather than calling
  this from one that is already history (see the moduledoc).
  """
  @spec drop_default_exclusion(String.t()) :: :ok
  def drop_default_exclusion(table) do
    table |> drop_default_exclusion_sql() |> Enum.each(&Ecto.Migration.execute/1)
  end

  @doc """
  The statements `partition_by_month/2` executes, in order, as strings.
  Raises `ArgumentError` for an invalid table name, option or month.
  """
  @spec partition_by_month_sql(String.t(), keyword()) :: [String.t()]
  def partition_by_month_sql(table, opts \\ []) do
    parts = Retention.table_parts!(table)
    months = months!(Keyword.get(opts, :months, []))

    old = Retention.qualify(parts, parts.name)
    new_name = Retention.derived_name!(parts.name <> "_new")
    new = Retention.qualify(parts, new_name)
    new_pkey = Retention.derived_name!(new_name <> "_pkey")
    final_pkey = Retention.derived_name!(parts.name <> "_pkey")

    default_name = Retention.derived_name!(parts.name <> "_default")
    default = Retention.qualify(parts, default_name)
    default_excl = Retention.identity_exclusion_name(default_name)

    month_partitions =
      months |> Enum.map(&Retention.month_partition!(table, &1)) |> Enum.uniq_by(& &1.name)

    [
      guard_plain_table_sql(table, old),
      "LOCK TABLE #{old} IN ACCESS EXCLUSIVE MODE",
      "CREATE TABLE #{new} (LIKE #{old} " <>
        "INCLUDING DEFAULTS INCLUDING GENERATED INCLUDING IDENTITY " <>
        "INCLUDING STORAGE INCLUDING COMMENTS) PARTITION BY RANGE (fetched_at)",
      "CREATE TABLE #{default} PARTITION OF #{new} DEFAULT"
    ] ++
      Enum.map(month_partitions, fn part ->
        "CREATE TABLE #{part.qualified} PARTITION OF #{new} #{part.for_values}"
      end) ++
      [
        copy_rows_sql(old, new),
        "ALTER TABLE #{new} ADD CONSTRAINT #{Retention.quote_ident(new_pkey)} " <>
          "PRIMARY KEY (id, fetched_at, valid_at WITHOUT OVERLAPS)",
        add_exclusion_sql(default, default_excl)
      ] ++
      Enum.map(month_partitions, &add_exclusion_sql(&1.qualified, &1.exclusion)) ++
      [
        "DROP TABLE #{old}",
        "ALTER TABLE #{new} RENAME TO #{Retention.quote_ident(parts.name)}",
        "ALTER TABLE #{old} RENAME CONSTRAINT #{Retention.quote_ident(new_pkey)} " <>
          "TO #{Retention.quote_ident(final_pkey)}"
      ]
  end

  @doc """
  The statements `default_exclusion/1` executes: one guarded `DO` block
  that finds the DEFAULT partition of `table` through
  `pg_partitioned_table.partdefid` and adds the identity exclusion only
  when `pg_constraint` shows it absent. Raises when the table is missing
  or has no DEFAULT partition; raises `ArgumentError` for an invalid table
  name.
  """
  @spec default_exclusion_sql(String.t()) :: [String.t()]
  def default_exclusion_sql(table) do
    on_default_partition(table, """
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conrelid = default_oid AND conname = excl_name
      ) THEN
        EXECUTE format(
          'ALTER TABLE %s ADD CONSTRAINT %I #{Retention.identity_exclusion()}',
          default_oid::regclass,
          excl_name
        );
      END IF;
    """)
  end

  @doc """
  The statements `drop_default_exclusion/1` executes: one guarded `DO`
  block that finds the DEFAULT partition of `table` as
  `default_exclusion_sql/1` does and drops its identity exclusion if it
  is there. Raises when the table is missing or has no DEFAULT
  partition; raises `ArgumentError` for an invalid table name.
  """
  @spec drop_default_exclusion_sql(String.t()) :: [String.t()]
  def drop_default_exclusion_sql(table) do
    on_default_partition(table, """
      EXECUTE format(
        'ALTER TABLE %s DROP CONSTRAINT IF EXISTS %I',
        default_oid::regclass,
        excl_name
      );
    """)
  end

  # One `DO` block: resolve `table`'s DEFAULT partition (`default_oid`)
  # and its identity exclusion's name (`excl_name`), then run `action`.
  defp on_default_partition(table, action) do
    parts = Retention.table_parts!(table)
    parent = literal(Retention.qualify(parts, parts.name))

    [
      """
      DO $do$
      DECLARE
        parent oid := to_regclass(#{parent});
        default_oid oid;
        excl_name text;
      BEGIN
        IF parent IS NULL THEN
          RAISE EXCEPTION 'table % does not exist', #{parent};
        END IF;

        SELECT partdefid INTO default_oid FROM pg_partitioned_table WHERE partrelid = parent;

        IF default_oid IS NULL OR default_oid = 0 THEN
          RAISE EXCEPTION 'table % has no DEFAULT partition', #{parent};
        END IF;

        SELECT relname || '_identity_excl' INTO excl_name FROM pg_class WHERE oid = default_oid;

        IF octet_length(excl_name) > 63 THEN
          RAISE EXCEPTION 'constraint name % exceeds the 63-byte identifier limit', excl_name;
        END IF;

      #{action}END
      $do$
      """
    ]
  end

  defp months!(months) when is_list(months), do: months

  defp months!(months) do
    raise ArgumentError, ":months must be a list of \"YYYY-MM\" strings, got: #{inspect(months)}"
  end

  defp add_exclusion_sql(qualified, constraint) do
    "ALTER TABLE #{qualified} ADD CONSTRAINT #{Retention.quote_ident(constraint)} " <>
      Retention.identity_exclusion()
  end

  # The conversion drops the plain table: refuse anything else loudly
  # (a table that is already partitioned would otherwise be copied into a
  # sibling and dropped).
  defp guard_plain_table_sql(table, old) do
    """
    DO $do$
    BEGIN
      IF to_regclass(#{literal(old)}) IS NULL THEN
        RAISE EXCEPTION 'table % does not exist', #{literal(table)};
      END IF;

      IF (SELECT relkind FROM pg_class WHERE oid = to_regclass(#{literal(old)})) <> 'r' THEN
        RAISE EXCEPTION 'table % is already partitioned (or is not a plain table); use default_exclusion/1 instead', #{literal(table)};
      END IF;
    END
    $do$
    """
  end

  # Rows are copied by an explicit column list read from the catalog — in
  # the old table's order, generated columns excluded (they cannot be
  # inserted) — so nothing is hand-copied and nothing depends on column
  # positions. OVERRIDING SYSTEM VALUE keeps identity values verbatim.
  defp copy_rows_sql(old, new) do
    """
    DO $do$
    DECLARE
      columns text;
    BEGIN
      SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) INTO columns
        FROM pg_attribute
       WHERE attrelid = to_regclass(#{literal(old)})
         AND attnum > 0 AND NOT attisdropped AND attgenerated = '';

      EXECUTE format(
        'INSERT INTO %s (%s) OVERRIDING SYSTEM VALUE SELECT %s FROM %s',
        #{literal(new)}, columns, columns, #{literal(old)}
      );
    END
    $do$
    """
  end

  # A SQL string literal. Table names are validated identifiers, so no
  # single quote can appear; doubling is belt and braces.
  defp literal(string), do: "'" <> String.replace(string, "'", "''") <> "'"
end
