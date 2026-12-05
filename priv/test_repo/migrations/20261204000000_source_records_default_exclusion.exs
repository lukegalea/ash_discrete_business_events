# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Test.Repo.Migrations.SourceRecordsDefaultExclusion do
  @moduledoc """
  The DEFAULT partition of the raw table carries the same per-partition
  identity exclusion as every month partition.

  `20261017100000_partition_source_records` (already applied on databases,
  so left as it was) gave the month partitions the exclusion but not the
  catch-all: two overlapping periods of one identity could coexist while
  their month was still unsliced. This adds it.

  The SQL is copied from
  `AshDiscreteBusinessEvents.Retention.Migration.default_exclusion_sql/1`
  (`up`) and `drop_default_exclusion_sql/1` (`down`), not called: a
  migration is history and must not change when the package does (the
  pattern the Retention.Migration moduledoc asks hosts to follow). Both
  check the catalog first, so running either twice is a no-op.
  """

  use Ecto.Migration

  def up do
    execute(~S"""
    DO $do$
    DECLARE
      parent oid := to_regclass('"source_records"');
      default_oid oid;
      excl_name text;
    BEGIN
      IF parent IS NULL THEN
        RAISE EXCEPTION 'table % does not exist', '"source_records"';
      END IF;

      SELECT partdefid INTO default_oid FROM pg_partitioned_table WHERE partrelid = parent;

      IF default_oid IS NULL OR default_oid = 0 THEN
        RAISE EXCEPTION 'table % has no DEFAULT partition', '"source_records"';
      END IF;

      SELECT relname || '_identity_excl' INTO excl_name FROM pg_class WHERE oid = default_oid;

      IF octet_length(excl_name) > 63 THEN
        RAISE EXCEPTION 'constraint name % exceeds the 63-byte identifier limit', excl_name;
      END IF;

      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conrelid = default_oid AND conname = excl_name
      ) THEN
        EXECUTE format(
          'ALTER TABLE %s ADD CONSTRAINT %I EXCLUDE USING gist (source WITH =, stream WITH =, external_id WITH =, region WITH =, valid_at WITH &&)',
          default_oid::regclass,
          excl_name
        );
      END IF;
    END
    $do$
    """)
  end

  def down do
    execute(~S"""
    DO $do$
    DECLARE
      parent oid := to_regclass('"source_records"');
      default_oid oid;
      excl_name text;
    BEGIN
      IF parent IS NULL THEN
        RAISE EXCEPTION 'table % does not exist', '"source_records"';
      END IF;

      SELECT partdefid INTO default_oid FROM pg_partitioned_table WHERE partrelid = parent;

      IF default_oid IS NULL OR default_oid = 0 THEN
        RAISE EXCEPTION 'table % has no DEFAULT partition', '"source_records"';
      END IF;

      SELECT relname || '_identity_excl' INTO excl_name FROM pg_class WHERE oid = default_oid;

      IF octet_length(excl_name) > 63 THEN
        RAISE EXCEPTION 'constraint name % exceeds the 63-byte identifier limit', excl_name;
      END IF;

      EXECUTE format(
        'ALTER TABLE %s DROP CONSTRAINT IF EXISTS %I',
        default_oid::regclass,
        excl_name
      );
    END
    $do$
    """)
  end
end
