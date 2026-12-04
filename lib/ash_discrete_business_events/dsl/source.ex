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

  A stream may declare its own `region_resolver`, which wins over the
  source's (`region_resolver/2`). `regions` belong to the source alone:
  a stream's resolver narrows its own answers, and admission checks
  every answer against the source's list (`allowed_regions/2`).
  """

  alias AshDiscreteBusinessEvents.Dsl.Source.Stream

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
  The region resolver that decides `stream`'s records: the stream's own
  `region_resolver` when it declares one, otherwise the source's; `nil`
  when neither does (every record lands in the source's `region`).
  """
  @spec region_resolver(t(), Stream.t()) :: {module(), atom(), [term()]} | nil
  def region_resolver(%__MODULE__{region_resolver: resolver}, %Stream{region_resolver: nil}),
    do: resolver

  def region_resolver(%__MODULE__{}, %Stream{region_resolver: resolver}), do: resolver

  @doc """
  The regions a record of `stream` may be admitted into: the source's
  `region` plus its `regions`, whichever resolver applies. A stream's
  resolver narrows its own answers; admission checks each against this
  list.
  """
  @spec allowed_regions(t(), Stream.t()) :: [atom()]
  def allowed_regions(%__MODULE__{} = source, %Stream{}), do: source_regions(source)

  @doc """
  The regions a record of this source may be admitted into: `region`
  plus the declared `regions`.
  """
  @deprecated "Use allowed_regions/2, which answers for one stream"
  @spec allowed_regions(t()) :: [atom()]
  def allowed_regions(%__MODULE__{} = source), do: source_regions(source)

  defp source_regions(%__MODULE__{region: region, regions: regions}),
    do: Enum.uniq([region | regions])
end
