# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Test.Repo.Migrations.AddSourceRecordsEndedVersionsIndex do
  @moduledoc """
  The index `Retention.purge_ended_before/3` deletes through:
  `(region, upper(valid_at))` over the versions whose period has ended.

  Generated with `mix ash.codegen add_source_records_ended_versions_index`
  from the index the `:source_record` macro declares. The index is
  `concurrently: true`, so codegen put it in a migration of its own,
  outside a transaction. Codegen also re-proposed the fixture tables
  earlier hand-written migrations created (they have no snapshots) in a
  second migration; that one is not kept.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create index(:source_records, [:region, "upper(valid_at)"],
             name: "source_records_ended_versions_index",
             concurrently: true,
             where: "NOT upper_inf(valid_at)"
           )
  end

  def down do
    drop_if_exists(
      index(:source_records, [:region, "upper(valid_at)"],
        name: "source_records_ended_versions_index"
      )
    )
  end
end
