# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.RetentionPartitionsTest do
  @moduledoc """
  The partition maintenance machinery: the DEFAULT partition's identity
  exclusion, `Retention.ensure_partitions!/3` (rolling months, including
  moving rows that already landed in DEFAULT), and the
  `Retention.Migration` helper that converts a codegen-created plain table
  into the RANGE(fetched_at)-partitioned shape without a hand-copied
  column list.

  DDL is transactional in Postgres, so the sandbox rolls every partition
  and scratch table created here back.
  """

  use ExUnit.Case, async: false

  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord
  alias AshDiscreteBusinessEvents.Retention
  alias AshDiscreteBusinessEvents.Retention.Migration
  alias AshDiscreteBusinessEvents.Test.Repo

  @moduletag :db

  # A month with no explicit partition in the fixture year (2026 only).
  @unsliced ~D[2031-03-10]

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo)

    :ok
  end

  describe "the DEFAULT partition's identity exclusion" do
    test "is equivalent to a month partition's" do
      assert constraint_def("source_records_default_identity_excl") ==
               constraint_def("source_records_2026_10_identity_excl")

      assert constraint_def("source_records_default_identity_excl") =~ "EXCLUDE USING gist"
    end

    test "refuses two overlapping periods of one identity landed in an unsliced month" do
      insert_raw("source_records", "overlap-1", "2031-07-01", "2031-07-20")

      assert {:error, %Postgrex.Error{postgres: %{code: :exclusion_violation}}} =
               insert_raw_result("source_records", "overlap-1", "2031-07-10", "2031-07-25")
    end
  end

  describe "ensure_partitions!/3" do
    test "creates the current month and months_ahead more, each with the exclusion" do
      assert [
               %{partition: "source_records_2031_03", created?: true, moved_from_default: 0},
               %{partition: "source_records_2031_04", created?: true, moved_from_default: 0},
               %{partition: "source_records_2031_05", created?: true, moved_from_default: 0}
             ] =
               Retention.ensure_partitions!(Repo, "source_records",
                 months_ahead: 2,
                 today: @unsliced
               )

      for month <- ["2031_03", "2031_04", "2031_05"] do
        assert constraint_def("source_records_#{month}_identity_excl") ==
                 constraint_def("source_records_default_identity_excl")
      end
    end

    test "rolls across a year boundary" do
      names =
        "source_records"
        |> then(&Retention.ensure_partitions!(Repo, &1, months_ahead: 2, today: ~D[2031-11-30]))
        |> Enum.map(& &1.partition)

      assert names == [
               "source_records_2031_11",
               "source_records_2031_12",
               "source_records_2032_01"
             ]
    end

    test "moves rows already sitting in DEFAULT, atomically, and the resource still reads them" do
      external_id = "move-" <> Integer.to_string(System.unique_integer([:positive]))

      landed =
        SourceRecord.land!(%{
          source: :salesforce,
          stream: :opportunity,
          external_id: external_id,
          region: :us,
          residency_tag: "us",
          raw_payload: %{"stage" => "Qualification", "amount" => 1250},
          source_metadata: %{"adapter" => "partition-test"},
          cursor: %{"system_modstamp" => "2031-03-05T10:00:00+0000"},
          fetched_at: ~U[2031-03-05 10:00:00.000000Z]
        })

      assert partition_of(landed.id) == "source_records_default"

      assert [
               %{partition: "source_records_2031_03", created?: true, moved_from_default: 1},
               %{partition: "source_records_2031_04", created?: true, moved_from_default: 0}
             ] =
               Retention.ensure_partitions!(Repo, "source_records",
                 months_ahead: 1,
                 today: @unsliced
               )

      assert partition_of(landed.id) == "source_records_2031_03"
      assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM source_records_default")

      read =
        SourceRecord.at!(
          :salesforce,
          :opportunity,
          external_id,
          :us,
          ~U[2031-03-06 00:00:00.000000Z]
        )

      assert read.id == landed.id
      assert read.valid_at == landed.valid_at
      assert read.raw_payload == landed.raw_payload
      assert read.fetched_at == landed.fetched_at

      assert constraint_def("source_records_2031_03_identity_excl") ==
               constraint_def("source_records_default_identity_excl")

      # A second run is a no-op.
      assert [
               %{partition: "source_records_2031_03", created?: false, moved_from_default: 0},
               %{partition: "source_records_2031_04", created?: false, moved_from_default: 0}
             ] =
               Retention.ensure_partitions!(Repo, "source_records",
                 months_ahead: 1,
                 today: @unsliced
               )

      assert partition_of(landed.id) == "source_records_2031_03"
    end

    test "moves only the month's rows and leaves the rest of DEFAULT alone" do
      mar = SourceRecord.land!(landing("keep-mar", ~U[2031-03-05 10:00:00.000000Z]))
      jun = SourceRecord.land!(landing("keep-jun", ~U[2031-06-05 10:00:00.000000Z]))

      assert %{partition: "source_records_2031_03", moved_from_default: 1} =
               Retention.ensure_partition!(Repo, "source_records", ~D[2031-03-01])

      assert partition_of(mar.id) == "source_records_2031_03"
      assert partition_of(jun.id) == "source_records_default"
    end

    test "ensure_partition!/2 keeps its :ok contract and also moves DEFAULT rows" do
      row = SourceRecord.land!(landing("compat", ~U[2031-08-05 10:00:00.000000Z]))

      assert :ok = Retention.ensure_partition!(SourceRecord, "2031-08")
      assert partition_of(row.id) == "source_records_2031_08"
      assert :ok = Retention.ensure_partition!(SourceRecord, "2031-08")
    end

    test "a failed move leaves nothing behind" do
      # Two overlapping periods of one identity in DEFAULT (no exclusion
      # on the table below — only the month partition would reject them).
      Repo.query!(
        "ALTER TABLE source_records_default DROP CONSTRAINT source_records_default_identity_excl"
      )

      insert_raw("source_records", "atomic-1", "2031-09-01", "2031-09-20")
      insert_raw("source_records", "atomic-1", "2031-09-10", "2031-09-25")

      assert_raise Postgrex.Error, fn ->
        Retention.ensure_partition!(Repo, "source_records", "2031-09")
      end

      # The month was not created and DEFAULT still holds both rows.
      assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('source_records_2031_09')::text")
      assert %{rows: [[2]]} = Repo.query!("SELECT count(*) FROM source_records_default")
    end

    test "requires a non-negative integer months_ahead" do
      assert_raise ArgumentError, ~r/months_ahead/, fn ->
        Retention.ensure_partitions!(Repo, "source_records", today: @unsliced)
      end

      assert_raise ArgumentError, ~r/months_ahead/, fn ->
        Retention.ensure_partitions!(Repo, "source_records", months_ahead: -1)
      end
    end

    test "concurrent calls for one table serialize on the table's advisory lock" do
      %{rows: [[oid]]} = Repo.query!("SELECT 'source_records'::regclass::oid")
      key = Retention.maintenance_lock_key(oid)

      # Another node is mid-run: it holds the table's maintenance lock.
      other_node = raw_conn()
      Postgrex.query!(other_node, "SELECT pg_advisory_lock($1)", [key])

      run =
        Task.async(fn ->
          Retention.ensure_partitions!(Repo, "source_records",
            months_ahead: 0,
            today: @unsliced
          )
        end)

      # It waits for the other node before it looks at any month.
      assert Task.yield(run, 300) == nil

      Postgrex.query!(other_node, "SELECT pg_advisory_unlock($1)", [key])

      assert [%{partition: "source_records_2031_03", created?: true}] = Task.await(run, 30_000)
    end
  end

  describe "table-name validation" do
    test "rejects names that are not plain (optionally schema-qualified) identifiers" do
      for bad <- ["source records", "source_records;drop", "1abc", "a.b.c", "\"quoted\"", ""] do
        assert_raise ArgumentError, ~r/table/, fn ->
          Retention.ensure_partitions!(Repo, bad, months_ahead: 0, today: @unsliced)
        end

        assert_raise ArgumentError, ~r/table/, fn ->
          Retention.ensure_partition!(Repo, bad, "2031-03")
        end

        assert_raise ArgumentError, ~r/table/, fn -> Migration.partition_by_month_sql(bad, []) end
        assert_raise ArgumentError, ~r/table/, fn -> Migration.default_exclusion_sql(bad) end
        assert_raise ArgumentError, ~r/table/, fn -> Migration.drop_default_exclusion_sql(bad) end
      end
    end

    test "rejects names whose derived partition or constraint names exceed Postgres' limit" do
      long = String.duplicate("a", 50)

      assert_raise ArgumentError, ~r/63/, fn ->
        Retention.ensure_partition!(Repo, long, "2031-03")
      end
    end

    test "rejects a table that does not exist or is not partitioned" do
      assert_raise ArgumentError, ~r/does not exist/, fn ->
        Retention.ensure_partition!(Repo, "no_such_table_here", "2031-03")
      end

      Repo.query!("CREATE TABLE plain_not_partitioned (id int, fetched_at timestamptz)")

      assert_raise ArgumentError, ~r/not RANGE-partitioned/, fn ->
        Retention.ensure_partition!(Repo, "plain_not_partitioned", "2031-03")
      end
    end

    test "rejects a malformed month" do
      assert_raise ArgumentError, ~r/month/, fn ->
        Retention.ensure_partition!(Repo, "source_records", "2031-13")
      end

      assert_raise ArgumentError, ~r/month/, fn ->
        Retention.ensure_partition!(Repo, "source_records", "March")
      end
    end
  end

  describe "Retention.Migration.partition_by_month_sql/2" do
    @scratch "scratch_source_records"

    test "converts a codegen-shaped plain table into the partitioned shape" do
      create_codegen_table(@scratch)

      insert_scratch("scratch-may", "2031-05-15 12:00:00")
      insert_scratch("scratch-jun", "2031-06-15 12:00:00")

      columns_before = columns(@scratch)
      assert length(columns_before) == 12

      run_sql(Migration.partition_by_month_sql(@scratch, months: ["2031-05"]))

      # Partitioned by RANGE (fetched_at), under the original name.
      assert %{rows: [["RANGE (fetched_at)"]]} =
               Repo.query!("SELECT pg_get_partkeydef('#{@scratch}'::regclass)")

      # Every column, in order, with the same types, nullability, defaults.
      assert columns(@scratch) == columns_before

      # The primary key is the partitioned one, named the usual way.
      assert constraint_def("#{@scratch}_pkey") ==
               "PRIMARY KEY (id, fetched_at, valid_at WITHOUT OVERLAPS)"

      # Rows preserved and routed: one month partition, the rest in DEFAULT.
      assert %{rows: [[2]]} = Repo.query!("SELECT count(*) FROM #{@scratch}")

      assert scratch_partitions() == [
               {"scratch-jun", "#{@scratch}_default"},
               {"scratch-may", "#{@scratch}_2031_05"}
             ]

      # The old table's own identity constraint went with it; the identity
      # is now enforced per partition, DEFAULT included.
      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM pg_constraint WHERE conname = '#{@scratch}_unique_observation_index'"
               )

      reference = constraint_def("source_records_default_identity_excl")
      assert constraint_def("#{@scratch}_default_identity_excl") == reference
      assert constraint_def("#{@scratch}_2031_05_identity_excl") == reference

      # No leftover helper table.
      assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('#{@scratch}_new')::text")

      # The runtime machinery works on the converted table: June's row
      # moves out of DEFAULT into its new partition.
      assert [
               %{
                 partition: "scratch_source_records_2031_06",
                 created?: true,
                 moved_from_default: 1
               },
               %{
                 partition: "scratch_source_records_2031_07",
                 created?: true,
                 moved_from_default: 0
               }
             ] =
               Retention.ensure_partitions!(Repo, @scratch,
                 months_ahead: 1,
                 today: ~D[2031-06-10]
               )

      assert scratch_partitions() == [
               {"scratch-jun", "#{@scratch}_2031_06"},
               {"scratch-may", "#{@scratch}_2031_05"}
             ]
    end

    test "works without months: everything lands in DEFAULT" do
      create_codegen_table(@scratch)
      insert_scratch("scratch-aug", "2031-08-15 12:00:00")

      run_sql(Migration.partition_by_month_sql(@scratch, []))

      assert scratch_partitions() == [{"scratch-aug", "#{@scratch}_default"}]
    end

    test "refuses a table that is already partitioned" do
      assert_raise Postgrex.Error, ~r/already partitioned/, fn ->
        run_sql(Migration.partition_by_month_sql("source_records", []))
      end
    end

    test "a landing during the conversion waits for the lock and is not lost" do
      table = "lock_probe_#{System.unique_integer([:positive])}"
      admin = raw_conn()

      on_exit(fn ->
        cleanup = raw_conn_unlinked()
        Postgrex.query!(cleanup, ~s(DROP TABLE IF EXISTS "#{table}" CASCADE), [])
        GenServer.stop(cleanup)
      end)

      # A committed plain table, visible to other connections.
      create_codegen_table(table, &Postgrex.query!(admin, &1, []))

      Postgrex.query!(admin, insert_scratch_sql(table, "before", "2031-05-15 12:00:00"), [])

      statements = Migration.partition_by_month_sql(table, months: [])
      copy_at = Enum.find_index(statements, &(&1 =~ "INSERT INTO"))
      {through_copy, rest} = Enum.split(statements, copy_at + 1)

      migrator = raw_conn()
      test_pid = self()

      migration =
        Task.async(fn ->
          Postgrex.transaction(migrator, fn conn ->
            Enum.each(through_copy, &Postgrex.query!(conn, &1, []))
            send(test_pid, :copied)

            receive do
              :continue -> Enum.each(rest, &Postgrex.query!(conn, &1, []))
            end
          end)
        end)

      assert_receive :copied, 30_000

      # A landing after the copy: it must wait rather than write into the
      # table about to be dropped.
      writer = raw_conn()

      landing =
        Task.async(fn ->
          Postgrex.query!(writer, insert_scratch_sql(table, "during", "2031-05-16 12:00:00"), [])
        end)

      assert Task.yield(landing, 300) == nil

      send(migration.pid, :continue)
      assert {:ok, :ok} = Task.await(migration, 30_000)
      assert %{num_rows: 1} = Task.await(landing, 30_000)

      # Both rows are in the partitioned table.
      assert %{rows: [["RANGE (fetched_at)"]]} =
               Postgrex.query!(admin, "SELECT pg_get_partkeydef('#{table}'::regclass)", [])

      assert %{rows: [["before"], ["during"]]} =
               Postgrex.query!(admin, "SELECT external_id FROM #{table} ORDER BY external_id", [])
    end
  end

  describe "Retention.Migration.default_exclusion_sql/1" do
    test "adds the exclusion when absent and is a no-op when present" do
      Repo.query!(
        "ALTER TABLE source_records_default DROP CONSTRAINT source_records_default_identity_excl"
      )

      assert %{rows: []} =
               Repo.query!(
                 "SELECT 1 FROM pg_constraint WHERE conname = 'source_records_default_identity_excl'"
               )

      run_sql(Migration.default_exclusion_sql("source_records"))
      run_sql(Migration.default_exclusion_sql("source_records"))

      assert constraint_def("source_records_default_identity_excl") ==
               constraint_def("source_records_2026_10_identity_excl")
    end

    test "drop_default_exclusion_sql/1 undoes it, and both are idempotent" do
      run_sql(Migration.drop_default_exclusion_sql("source_records"))
      assert constraint_def("source_records_default_identity_excl") == nil
      # the month partitions' exclusions are not touched
      assert constraint_def("source_records_2026_10_identity_excl") != nil

      # a second down finds nothing to drop and does not fail
      run_sql(Migration.drop_default_exclusion_sql("source_records"))

      # the up puts back exactly what was there
      run_sql(Migration.default_exclusion_sql("source_records"))

      assert constraint_def("source_records_default_identity_excl") ==
               constraint_def("source_records_2026_10_identity_excl")
    end

    test "drop_default_exclusion_sql/1 refuses a table without a DEFAULT partition" do
      Repo.query!("CREATE TABLE plain_no_default (id int, fetched_at timestamptz)")

      assert_raise Postgrex.Error, ~r/has no DEFAULT partition/, fn ->
        run_sql(Migration.drop_default_exclusion_sql("plain_no_default"))
      end
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp landing(external_id, fetched_at) do
    %{
      source: :salesforce,
      stream: :opportunity,
      external_id: external_id <> "-" <> Integer.to_string(System.unique_integer([:positive])),
      region: :us,
      residency_tag: "us",
      raw_payload: %{"stage" => "Qualification"},
      source_metadata: %{"adapter" => "partition-test"},
      cursor: %{"system_modstamp" => DateTime.to_iso8601(fetched_at)},
      fetched_at: fetched_at
    }
  end

  defp run_sql(statements), do: Enum.each(statements, &Repo.query!/1)

  defp constraint_def(name) do
    case Repo.query!(
           "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = $1",
           [name]
         ) do
      %{rows: [[definition]]} -> definition
      %{rows: []} -> nil
    end
  end

  defp partition_of(record_id) do
    %{rows: [[name]]} =
      Repo.query!(
        "SELECT tableoid::regclass::text FROM source_records WHERE id = $1",
        [Ecto.UUID.dump!(record_id)]
      )

    name
  end

  defp insert_raw(table, external_id, from, to) do
    {:ok, _} = insert_raw_result(table, external_id, from, to)
  end

  defp insert_raw_result(table, external_id, from, to) do
    Repo.query(
      "INSERT INTO #{table} (source, stream, external_id, region, residency_tag, raw_payload, fetched_at, valid_at) " <>
        "VALUES ('salesforce', 'opportunity', '#{external_id}', 'us', 'us', '{}', '#{from} 00:00:00+00', " <>
        "tstzrange('#{from} 00:00:00+00', '#{to} 00:00:00+00'))"
    )
  end

  # Rows of the scratch table as {external_id, partition}, ordered.
  defp scratch_partitions do
    %{rows: rows} =
      Repo.query!(
        "SELECT external_id, tableoid::regclass::text FROM #{@scratch} ORDER BY external_id"
      )

    Enum.map(rows, fn [external_id, partition] -> {external_id, partition} end)
  end

  defp insert_scratch(external_id, fetched_at) do
    Repo.query!(insert_scratch_sql(@scratch, external_id, fetched_at))
  end

  defp insert_scratch_sql(table, external_id, fetched_at) do
    "INSERT INTO #{table} (source, stream, external_id, region, residency_tag, raw_payload, fetched_at, valid_at) " <>
      "VALUES ('salesforce', 'opportunity', '#{external_id}', 'us', 'us', '{\"k\": 1}', '#{fetched_at}', " <>
      "tstzrange('#{fetched_at}+00', NULL))"
  end

  # A connection of its own, outside the sandbox: it sees only committed
  # tables and takes locks independently of the test's connection.
  defp raw_conn do
    start_supervised!(%{
      id: make_ref(),
      start: {Postgrex, :start_link, [raw_conn_opts()]}
    })
  end

  defp raw_conn_unlinked do
    {:ok, conn} = Postgrex.start_link(raw_conn_opts())
    conn
  end

  defp raw_conn_opts do
    Repo.config() |> Keyword.take([:hostname, :port, :username, :password, :database])
  end

  defp columns(table) do
    %{rows: rows} =
      Repo.query!(
        "SELECT a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull, " <>
          "pg_get_expr(d.adbin, d.adrelid) " <>
          "FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum " <>
          "WHERE a.attrelid = $1::text::regclass AND a.attnum > 0 AND NOT a.attisdropped " <>
          "ORDER BY a.attnum",
        [table]
      )

    rows
  end

  # The statements of priv/test_repo/migrations/20261009145447_add_source_record.exs,
  # as Ecto renders them, against a scratch table name.
  defp create_codegen_table(table, query \\ &Repo.query!/1) do
    query.("""
    CREATE TABLE #{table} (
      id uuid NOT NULL DEFAULT gen_random_uuid(),
      source text NOT NULL,
      stream text NOT NULL,
      external_id text NOT NULL,
      region text NOT NULL,
      residency_tag text NOT NULL,
      raw_payload jsonb NOT NULL,
      source_metadata jsonb,
      cursor jsonb,
      fetched_at timestamp(6) NOT NULL,
      valid_at tstzrange NOT NULL
    )
    """)

    query.("ALTER TABLE #{table} ADD PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)")

    query.("""
    ALTER TABLE #{table}
      ADD COLUMN recorded_at timestamp(6) NOT NULL DEFAULT (now() AT TIME ZONE 'utc')
    """)

    query.(
      "ALTER TABLE #{table} ADD CONSTRAINT #{table}_unique_observation_index " <>
        "EXCLUDE USING gist (source WITH =, stream WITH =, external_id WITH =, region WITH =, valid_at WITH &&)"
    )
  end
end
