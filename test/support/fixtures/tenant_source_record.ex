# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.TenantSourceRecord do
  @moduledoc """
  A SourceRecord over the same table as `Fixtures.SourceRecord`, made
  multitenant by attribute. It uses the existing `residency_tag` column
  as the tenant column, so it needs no table of its own. Never migrated;
  it proves that a read (`:history` included) is scoped to the tenant.
  """

  use Ash.Resource,
    domain: AshDiscreteBusinessEvents.Fixtures.Domain,
    data_layer: AshPostgres.DataLayer

  use AshDiscreteBusinessEvents.Resources, :source_record

  postgres do
    table "source_records"
    repo AshDiscreteBusinessEvents.Test.Repo
    migrate? false
  end

  multitenancy do
    strategy :attribute
    attribute :residency_tag
  end
end
