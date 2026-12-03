# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Simulation.Outcome do
  @moduledoc """
  An outcome model conditioned on an intervention, run on common random
  numbers.

  A model is a module that declares the random streams it reads
  (`c:streams/0`) and turns the intervention's `features` plus one draw
  per stream into an outcome (`c:outcome/2`). `simulate/3` supplies the
  draws from `AshDiscreteBusinessEvents.Simulation.Identity`, keyed by
  `(subject, stream, replication)` only. The features reach the model,
  never the seed: two interventions that differ in one assignment read
  the same numbers, so a difference between their outcomes is the
  intervention's and not the dice's.

  The model is pure. It must not read the clock, draw its own random
  numbers or touch storage, or the same streams stop meaning the same
  numbers. A host that keeps its outcome model as a pinned document
  wraps it in a module of this behaviour and carries the pin in its own
  records.

  ## Example

      defmodule Visits do
        @behaviour AshDiscreteBusinessEvents.Simulation.Outcome

        def streams, do: ["no_show"]

        def outcome(%{reminder?: reminder?}, %{"no_show" => draw}) do
          if draw < if(reminder?, do: 0.05, else: 0.15), do: :no_show, else: :attended
        end
      end

      Outcome.simulate(Visits, %{reminder?: true},
        subject: "visit-1", replication_id: 0)
  """

  alias AshDiscreteBusinessEvents.Simulation.Identity

  @typedoc "A float in `[0.0, 1.0)` for each stream the model declares."
  @type draws :: %{optional(binary()) => float()}

  @doc "The random stream ids the model reads; non-empty, unique, non-empty binaries."
  @callback streams() :: [binary(), ...]

  @doc "The outcome for an intervention's features given one draw per declared stream."
  @callback outcome(features :: map(), draws()) :: term()

  @doc """
  Simulates the model's outcome for `features` at `subject` and
  `replication_id`, drawing one number per declared stream.

  Raises `ArgumentError` for a model that is not a module of this
  behaviour, a bad stream declaration, features that are not a map, or
  any option other than `:subject` and `:replication_id` (a candidate
  id is never an input).
  """
  @spec simulate(module(), map(), keyword()) :: term()
  def simulate(model, features, opts) do
    unless is_map(features) do
      raise ArgumentError, "features must be a map, got: #{inspect(features)}"
    end

    streams = streams!(model)
    {subject, replication_id} = take!(opts)

    draws =
      Map.new(streams, fn stream ->
        {stream,
         Identity.draw(subject: subject, random_stream_id: stream, replication_id: replication_id)}
      end)

    model.outcome(features, draws)
  end

  defp streams!(model) do
    unless model?(model) do
      raise ArgumentError,
            "#{inspect(model)} is not an outcome model: it must export streams/0 and outcome/2"
    end

    streams = model.streams()

    unless streams?(streams) do
      raise ArgumentError,
            "#{inspect(model)}.streams/0 must return a non-empty list of unique, " <>
              "non-empty binaries, got: #{inspect(streams)}"
    end

    streams
  end

  defp model?(model) do
    is_atom(model) and Code.ensure_loaded?(model) and function_exported?(model, :streams, 0) and
      function_exported?(model, :outcome, 2)
  end

  defp streams?(streams) do
    is_list(streams) and streams != [] and
      Enum.all?(streams, &(is_binary(&1) and byte_size(&1) > 0)) and
      Enum.uniq(streams) == streams
  end

  defp take!(opts) when is_list(opts) do
    case Keyword.keys(opts) -- [:subject, :replication_id] do
      [] ->
        :ok

      [key | _] ->
        raise ArgumentError,
              "unknown key #{inspect(key)} — simulate/3 takes only :subject and :replication_id"
    end

    {Keyword.get(opts, :subject), Keyword.get(opts, :replication_id)}
  end

  defp take!(opts), do: raise(ArgumentError, "expected a keyword list, got: #{inspect(opts)}")
end
