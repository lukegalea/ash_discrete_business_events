# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Dsl.Source.Stream do
  @moduledoc """
  A declared stream within a source — the `stream` entity target.

  The stream is the second element of the SourceRecord identity tuple
  `(source, stream, external_id, region)` (design §1.3): two streams
  landing the same external id are two records, structurally.

  `region_resolver` is `nil` unless the stream declares one; then it
  wins over the source's (see
  `AshDiscreteBusinessEvents.Dsl.Source.region_resolver/2`). The regions
  a record may be admitted into are always the source's.
  `merges true` implies `query_all`.
  """

  defstruct name: nil,
            select: nil,
            where: nil,
            initial_window: nil,
            query_all: false,
            merges: false,
            lookback_seconds: 300,
            region_resolver: nil,
            __spark_metadata__: nil

  @type t :: %__MODULE__{
          name: atom() | nil,
          select: String.t() | nil,
          where: String.t() | nil,
          initial_window: String.t() | nil,
          query_all: boolean(),
          merges: boolean(),
          lookback_seconds: non_neg_integer(),
          region_resolver: {module(), atom(), [term()]} | nil
        }
end
