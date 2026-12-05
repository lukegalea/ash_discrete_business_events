# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Test.Repo.Migrations.AddRegionMemberships do
  @moduledoc """
  The temporal membership table (`region_memberships`, the
  `Fixtures.RegionMembership` fixture) a host-style policy reaches
  through a relationship.

  Generated with `mix ash.codegen add_region_memberships`, which also
  re-proposed the fixture tables an earlier hand-written migration
  created (they have no snapshots); only the `region_memberships`
  statements are kept.
  """

  use Ecto.Migration

  def up do
    create table(:region_memberships, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"))
      add(:region, :text, null: false)
      add(:user_id, :uuid, null: false)
      add(:valid_at, :tstzrange, null: false)
    end

    execute("ALTER TABLE \"region_memberships\" ADD PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)")
  end

  def down do
    drop(table(:region_memberships))
  end
end
