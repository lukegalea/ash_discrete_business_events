# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.GuardedSourceRecord do
  @moduledoc """
  A SourceRecord over the same table as `Fixtures.SourceRecord`, governed
  by a restrictive read policy: only an actor holding the `:reader` role
  may read. Never migrated and never queried; it exists so the backfill's
  authority check can be proven against a viewer without the grant.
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
      authorize_if actor_attribute_equals(:role, :reader)
    end
  end
end
