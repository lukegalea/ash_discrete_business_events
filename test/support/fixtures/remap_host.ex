# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.RemapHost do
  @moduledoc """
  The corpus host's second mapping version: the same source and mapping
  name with the amount no longer a canonical fact. `Mappings.Backfill`
  re-applies it over history landed under `CorpusHost`'s version.
  """

  use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

  business_events do
    source :salesforce do
      adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
      auth(:nango, provider: "salesforce")
      cursor(:system_modstamp)
      region(:us)
      rate_budget(daily: 250_000)

      stream :opportunity do
        select "SELECT Id, Name, StageName, Amount, CloseDate, SystemModstamp FROM Opportunity"
      end
    end

    mapping :opportunity_stage_changed do
      source {:salesforce, :opportunity}

      map(:stage, from: "StageName", type: :string)
      map(:occurred_at, from: "SystemModstamp", type: :utc_datetime_usec)

      constant(:source_system, value: "salesforce")

      unmapped_because(:close_date, "forecast metadata — not a canonical fact for this kind")
    end
  end
end
