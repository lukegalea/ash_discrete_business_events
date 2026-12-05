# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SourceRecord.Preparations.History do
  @moduledoc """
  The `:history` read — every landed version of a record, in landing
  order: narrows to the `source`, `stream` and `external_id` arguments
  (and `region` when given), sorts by period (`valid_at`, then `id`), and
  lifts the read's time pin.

  A read of a temporal resource is pinned to one instant (`now` when no
  `as_of` is given): the data layer adds `valid_at @> as_of`, so it
  returns one version per record. History is every period, so the pin is
  lifted in a `before_action` hook. That hook runs after the read is
  authorized and its tenant applied, and before the data layer query is
  built, so the host's policies and tenancy narrow the rows exactly as
  they narrow `:read`, `:by_identity` and `:at`; only the instant goes.
  """

  use Ash.Resource.Preparation

  @impl true
  def prepare(query, _opts, _context) do
    %{source: source, stream: stream, external_id: external_id} = query.arguments

    identity =
      case Map.get(query.arguments, :region) do
        nil -> [source: source, stream: stream, external_id: external_id]
        region -> [source: source, stream: stream, external_id: external_id, region: region]
      end

    query
    |> Ash.Query.do_filter(identity)
    |> Ash.Query.sort(valid_at: :asc, id: :asc)
    |> Ash.Query.before_action(&unpin/1)
  end

  # The pin rides on the query's `as_of` and, for related reads, in its
  # shared context; both go.
  defp unpin(query) do
    context =
      query.context
      |> Map.delete(:as_of)
      |> Map.update(:shared, %{}, &Map.delete(&1, :as_of))

    %{query | as_of: nil, context: context}
  end

  # Temporal safety: pure query work. It narrows by the caller's declared
  # identity and reads every period; no clock reads, no side effects.
  @impl true
  def temporal_safe?(_opts), do: true
end
