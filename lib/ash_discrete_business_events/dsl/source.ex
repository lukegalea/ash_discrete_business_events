# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Dsl.Source do
  @moduledoc """
  A declared external source — the `source` entity target.

  Declaration data only: the adapter boundary, auth placement, cursor
  strategy, region admission target (and, with a `region_resolver`, the
  further regions a record may be admitted into), advisory rate budget,
  and the streams this source serves. Execution lives in the job
  templates (BIZEV-6/7).
  """

  defstruct name: nil,
            adapter: nil,
            auth: [],
            cursor: nil,
            region: nil,
            regions: [],
            region_resolver: nil,
            rate_budget: [],
            streams: [],
            __spark_metadata__: nil

  @type t :: %__MODULE__{
          name: atom() | nil,
          adapter: module() | nil,
          auth: [AshDiscreteBusinessEvents.Dsl.Source.Auth.t()],
          cursor: atom() | nil,
          region: atom() | nil,
          regions: [atom()],
          region_resolver: {module(), atom(), [term()]} | nil,
          rate_budget: keyword(),
          streams: [AshDiscreteBusinessEvents.Dsl.Source.Stream.t()]
        }

  @doc """
  The regions a record of this source may be admitted into: `region`
  plus the declared `regions`. Admission checks the resolver's answer
  against this list, and `Adapters.Sync` a run-wide `:region`.
  """
  @spec allowed_regions(t()) :: [atom()]
  def allowed_regions(%__MODULE__{region: region, regions: regions}),
    do: Enum.uniq([region | regions])
end
