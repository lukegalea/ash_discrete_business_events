# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SourceRecord.Preparations.History do
  @moduledoc """
  The `:history` read — every landed version of a record: narrows to the
  `source`, `stream` and `external_id` arguments (and `region` when
  given), sorts by `region`, then the start of `valid_at`, then `id`, and
  lifts the time pin of the root query only.

  ## Order

  One region's versions form one timeline, oldest period first; the
  regions follow one another in `region` order (by its stored name), so
  two regions' versions never interleave. A record's periods never
  overlap, so the start of the period orders them as the period itself
  would; it is sorted on because a period (an `Ash.Range`) cannot be
  written into a keyset. `id` makes the sort total across records, as
  keyset pagination needs.

  ## The time pin

  A read of a temporal resource is pinned to one instant (`now` when no
  `as_of` is given): the data layer adds `valid_at @> as_of`, so it
  returns one version per record. History is every period, so a
  `before_action` hook clears the root query's `as_of`. The hook runs
  after the read is authorized and its tenant applied, so the host's
  policies and tenancy narrow the rows exactly as they narrow `:read`,
  `:by_identity` and `:at`.

  Only the root goes. The instant stays in the query's shared context,
  which is where related queries take theirs from: the `exists(...)`
  subqueries ash_sql builds for a policy (and for any relationship
  filter), and relationships and aggregates loaded on the results, answer
  at the read's own `now`. A policy such as
  `exists(org.memberships, user_id == ^actor(:id))` over a temporal
  membership therefore sees today's memberships, never a revoked one's
  past version. (ash_sql builds a relationship subquery through the
  destination's read action, which would also resolve a missing instant
  to `now`; keeping the shared instant means this does not depend on
  that.)

  Clearing the root pin mirrors what Ash does internally for a bulk
  write over a range (`Ash.Actions.Helpers.unscope_write_read_as_of/2`,
  which is private API) — except that it keeps the shared instant that
  helper also drops. When Ash offers a public way to read every period
  of a temporal resource, this hook is replaced by it.

  ## `as_of` is refused

  History has no instant of its own, so an explicit `as_of` is refused
  with `AshDiscreteBusinessEvents.SourceRecord.HistoryAsOf` rather than
  dropped. Ash resolves an unset `as_of` to `now` in the same field,
  before any preparation runs, so the two cannot be told apart by value
  alone: an `as_of` more than five seconds from the clock when the read
  is prepared is refused, and one within that is `now`, which is what the
  related reads answer at anyway.

  An `as_of` given to `Ash.read/2` for a query already built with
  `Ash.Query.for_read/4` never reaches the action: Ash keeps the instant
  the query was built with, for every read action.
  """

  use Ash.Resource.Preparation

  require Ash.Sort

  alias AshDiscreteBusinessEvents.SourceRecord.HistoryAsOf

  # How far the `as_of` Ash defaulted to `now` (a moment before this
  # preparation runs, in the same `for_read`) may sit from the clock here.
  @now_tolerance_ms 5_000

  # The period start's type, with its constraints spelled out: a keyset
  # dumps the sort values with them, and `:utc_datetime_usec` given no
  # constraints dumps as a whole-second `:utc_datetime`, which refuses the
  # microseconds.
  @period_start_type {:utc_datetime_usec, precision: :microsecond, timezone: :utc}

  @impl true
  def prepare(query, _opts, _context) do
    case refuse_as_of(query.as_of) do
      :ok ->
        query
        |> Ash.Query.do_filter(identity(query.arguments))
        |> Ash.Query.sort([
          {:region, :asc},
          {Ash.Sort.expr_sort(range_lower(valid_at), @period_start_type), :asc},
          {:id, :asc}
        ])
        |> Ash.Query.before_action(&unpin_root/1)

      {:error, error} ->
        Ash.Query.add_error(query, error)
    end
  end

  defp identity(%{source: source, stream: stream, external_id: external_id} = arguments) do
    case Map.get(arguments, :region) do
      nil -> [source: source, stream: stream, external_id: external_id]
      region -> [source: source, stream: stream, external_id: external_id, region: region]
    end
  end

  defp refuse_as_of(nil), do: :ok
  defp refuse_as_of(:now), do: :ok

  defp refuse_as_of(%DateTime{} = as_of) do
    if abs(DateTime.diff(as_of, DateTime.utc_now(), :millisecond)) <= @now_tolerance_ms,
      do: :ok,
      else: {:error, HistoryAsOf.exception(as_of: as_of)}
  end

  defp refuse_as_of(as_of), do: {:error, HistoryAsOf.exception(as_of: as_of)}

  # The root query's pin goes: its `as_of` (what the data layer turns into
  # `valid_at @> as_of`) and the top-level context key `Ash.Query.set_context/2`
  # would copy back onto it. `context.shared.as_of` stays: related reads and
  # policy subqueries take their instant from it.
  defp unpin_root(query), do: %{query | as_of: nil, context: Map.delete(query.context, :as_of)}

  # Temporal safety: narrows by the caller's declared identity and lifts
  # only the root pin; related reads keep the read's instant. The one
  # clock read compares a given `as_of` with now, to refuse it.
  @impl true
  def temporal_safe?(_opts), do: true
end
