# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.MemberScopedSourceRecord do
  @moduledoc """
  A SourceRecord over the same table as `Fixtures.SourceRecord`, whose
  reads are granted through a temporal relationship: an actor reads a
  record while it holds a membership of the record's region
  (`exists(memberships, user_id == ^actor(:id))`). Never migrated; it
  proves that `:history`, which reads every period of the records, still
  checks the membership now.
  """

  use Ash.Resource,
    domain: AshDiscreteBusinessEvents.Fixtures.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use AshDiscreteBusinessEvents.Resources, :source_record

  postgres do
    table "source_records"
    repo AshDiscreteBusinessEvents.Test.Repo
    migrate? false
  end

  relationships do
    has_many :memberships, AshDiscreteBusinessEvents.Fixtures.RegionMembership do
      source_attribute :region
      destination_attribute :region
      # Ash requires the period attributes of a relationship between two
      # temporal resources; it adds `range_overlaps(parent(valid_at),
      # valid_at)`: a membership counts for a version it overlapped.
      temporal_keys {:valid_at, :valid_at}
      public? true
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if expr(exists(memberships, user_id == ^actor(:id)))
    end
  end
end
