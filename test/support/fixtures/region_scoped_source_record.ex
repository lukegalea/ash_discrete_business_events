# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.RegionScopedSourceRecord do
  @moduledoc """
  A SourceRecord over the same table as `Fixtures.SourceRecord`, whose
  reads are scoped by a row filter: an actor reads the rows of its own
  `region` only. Never migrated; it proves that a read (`:history`
  included) is narrowed by the host's policies.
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

  policies do
    policy action_type(:read) do
      authorize_if expr(region == ^actor(:region))
    end
  end
end
