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
  their month was still unsliced. This adds it through
  `AshDiscreteBusinessEvents.Retention.Migration.default_exclusion/1` — the
  helper a host with an already-partitioned table uses — whose SQL checks
  the catalog first, so running it twice (or on a table that has it) is a
  no-op.

  Irreversible on purpose: the exclusion is the intended state, and
  re-opening the hole has no use.
  """

  use Ecto.Migration

  alias AshDiscreteBusinessEvents.Retention.Migration, as: PartitionMigration

  def up do
    PartitionMigration.default_exclusion("source_records")
  end

  def down do
    :ok
  end
end
