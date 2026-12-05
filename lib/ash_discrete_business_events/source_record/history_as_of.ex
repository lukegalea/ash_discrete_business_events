# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SourceRecord.HistoryAsOf do
  @moduledoc """
  A `:history` read was given an `as_of`. History returns every period of
  a record, so it has no instant to read at: the option is refused rather
  than silently dropped. Read one instant with `:at` instead.
  """

  use Splode.Error, fields: [:as_of], class: :invalid

  @impl true
  def message(%{as_of: as_of}) do
    "the :history read returns every period and takes no `as_of` (got #{inspect(as_of)}); " <>
      "read one instant with :at"
  end
end
