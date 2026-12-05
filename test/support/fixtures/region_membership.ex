# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.RegionMembership do
  @moduledoc """
  A temporal membership: a user may read a region's records while a
  version of their membership is valid. Revoking one closes its period,
  so its past versions stay in the table. It is what a host policy
  reaches through a relationship (`MemberScopedSourceRecord`), to prove
  that a `:history` read checks membership now, not at any past instant.
  """

  use Ash.Resource,
    domain: AshDiscreteBusinessEvents.Fixtures.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "region_memberships"
    repo AshDiscreteBusinessEvents.Test.Repo
  end

  temporal do
    strategy :context
    attribute :valid_at
  end

  attributes do
    uuid_primary_key :id
    attribute :region, :atom, allow_nil?: false, public?: true
    attribute :user_id, :uuid, allow_nil?: false, public?: true
  end

  actions do
    defaults [:read, :destroy, create: [:region, :user_id]]
  end
end
