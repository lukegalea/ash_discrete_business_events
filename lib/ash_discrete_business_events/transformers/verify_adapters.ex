# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ast-forks/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Transformers.VerifyAdapters do
  @moduledoc """
  The adapter boundary's conformance verifier (§13.2's ruling, delivered):
  a source whose `adapter` doesn't export every
  `AshDiscreteBusinessEvents.Adapters.Adapter` callback fails the host's
  COMPILATION, not the first sync; a source declaring more than one
  `auth` strategy is rejected outright (the promotion of
  `Info.auth_of/1`'s old compile warning); a source's `regions` that no
  `region_resolver` can use are rejected (nothing could ever admit a
  record into them): when neither the source nor any of its streams
  declares a resolver.

  A stream declaring `merges true` (which implies `query_all`) needs an
  adapter that exports `merged_into/2`; a stream declaring an
  `initial_window` needs an adapter whose `supports_initial_window?/0`
  (an optional callback) returns `true`, as an adapter that ignores the
  window would backfill unbounded. The adapter's own
  `stream_problems/1` (an optional callback; Bulk 2.0: a `merges`
  stream's `select` must name `MasterRecordId`) must find nothing. It
  runs for every stream, so an adapter can refuse what only it knows is
  wrong with a declaration.

  A TRANSFORMER, not a Spark verifier — on Elixir 1.20, verifier errors
  surface from `after_verify` and only *warn*, and a conformance refusal
  that compiles is not a refusal (the same ruling VerifyMappings takes).
  """

  use Spark.Dsl.Transformer

  alias AshDiscreteBusinessEvents.Adapters.Adapter
  alias AshDiscreteBusinessEvents.Info

  @callbacks [cursor_field: 1, fetch_batch: 5, api_calls_per_batch: 0]

  @impl true
  def transform(dsl) do
    module = Spark.Dsl.Transformer.get_persisted(dsl, :module)

    problems =
      dsl
      |> Info.sources()
      |> Enum.flat_map(&source_problems/1)

    case problems do
      [] ->
        {:ok, dsl}

      problems ->
        {:error,
         Spark.Error.DslError.exception(
           module: module,
           path: [:business_events],
           message: Enum.join(problems, "; ")
         )}
    end
  end

  defp source_problems(source) do
    Enum.concat([
      auth_problems(source),
      adapter_problems(source),
      region_problems(source),
      Enum.flat_map(source.streams, &stream_problems(source, &1))
    ])
    |> Enum.map(&"[source #{inspect(source.name)}] #{&1}")
  end

  # ADR 0011: ONE auth edge per source. More than one `auth` declaration
  # was tolerated with a warning in BIZEV-2/3; the boundary is real now,
  # and the ambiguity is a compile error.
  defp auth_problems(source) do
    case source.auth do
      [_single] ->
        []

      [] ->
        []

      auths ->
        [
          "declares #{length(auths)} auth strategies — a source has exactly ONE auth edge (ADR 0011); keep one `auth` declaration"
        ]
    end
  end

  # `regions` serve resolvers only: the source's, or any stream's.
  defp region_problems(%{regions: [_ | _], region_resolver: nil} = source) do
    if Enum.any?(source.streams, &(&1.region_resolver != nil)) do
      []
    else
      [
        "declares `regions` without a `region_resolver`: every record of a stream without " <>
          "a resolver lands in its `region`; declare the resolver (on the source or on a " <>
          "stream) or drop `regions`"
      ]
    end
  end

  defp region_problems(_source), do: []

  defp stream_problems(source, stream) do
    Enum.concat([
      merge_problems(source, stream),
      window_problems(source, stream),
      adapter_stream_problems(source, stream)
    ])
    |> Enum.map(&"stream #{inspect(stream.name)} #{&1}")
  end

  defp merge_problems(%{adapter: adapter}, %{merges: true}) when not is_nil(adapter) do
    if exports?(adapter, :merged_into, 2),
      do: [],
      else: [
        "declares `merges true`, but adapter #{inspect(adapter)} cannot report merges " <>
          "(no `merged_into/2`)"
      ]
  end

  defp merge_problems(_source, _stream), do: []

  defp window_problems(%{adapter: adapter}, %{initial_window: window})
       when is_binary(window) and not is_nil(adapter) do
    if exports?(adapter, :supports_initial_window?, 0) and adapter.supports_initial_window?(),
      do: [],
      else: [
        "declares `initial_window`, but adapter #{inspect(adapter)} does not support it " <>
          "(`supports_initial_window?/0`): the first sync would not be bounded"
      ]
  end

  defp window_problems(_source, _stream), do: []

  defp adapter_stream_problems(%{adapter: nil}, _stream), do: []

  defp adapter_stream_problems(%{adapter: adapter}, stream) do
    if exports?(adapter, :stream_problems, 1), do: adapter.stream_problems(stream), else: []
  end

  defp exports?(module, function, arity),
    do:
      Code.ensure_compiled(module) == {:module, module} and
        function_exported?(module, function, arity)

  defp adapter_problems(source) do
    case source.adapter do
      nil -> []
      adapter -> conformance_problems(source, adapter)
    end
  end

  defp conformance_problems(_source, adapter) do
    case Code.ensure_compiled(adapter) do
      {:module, ^adapter} ->
        missing =
          Enum.reject(@callbacks, fn {name, arity} -> function_exported?(adapter, name, arity) end)

        case missing do
          [] ->
            []

          missing ->
            [
              "adapter #{inspect(adapter)} does not conform to #{inspect(Adapter)}: " <>
                "missing #{Enum.map_join(missing, ", ", fn {n, a} -> "#{n}/#{a}" end)}. " <>
                "A source whose adapter is not conformance-complete must not compile — " <>
                "the alternative is discovering this at the first sync."
            ]
        end

      _ ->
        ["adapter #{inspect(adapter)} is not available (not compiled or not a module)"]
    end
  end
end
