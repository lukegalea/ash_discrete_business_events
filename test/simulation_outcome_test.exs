# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Simulation.OutcomeTest do
  @moduledoc false

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshDiscreteBusinessEvents.Simulation.{Identity, Outcome}

  defmodule Visits do
    @moduledoc false
    @behaviour AshDiscreteBusinessEvents.Simulation.Outcome

    def streams, do: ["no_show", "travel"]

    def outcome(%{reminder?: reminder?}, %{"no_show" => no_show, "travel" => travel}) do
      threshold = if reminder?, do: 0.05, else: 0.5
      %{no_show?: no_show < threshold, draws: {no_show, travel}}
    end
  end

  defmodule NoStreams do
    @moduledoc false
    def streams, do: []
    def outcome(_features, _draws), do: :never
  end

  defmodule DuplicateStreams do
    @moduledoc false
    def streams, do: ["a", "a"]
    def outcome(_features, _draws), do: :never
  end

  defmodule RecordsDraws do
    @moduledoc false
    def streams, do: ["s"]
    def outcome(features, draws), do: {features, draws}
  end

  # Hides the value from the compiler's type check so the runtime refusal is what is tested.
  defp opaque(value), do: value |> :erlang.term_to_binary() |> :erlang.binary_to_term()

  defp run(model, features, subject, replication_id) do
    Outcome.simulate(model, features, subject: subject, replication_id: replication_id)
  end

  property "two interventions read the same draws for the same subject and replication" do
    check all(
            subject <- string(:alphanumeric, min_length: 1, max_length: 24),
            replication_id <- integer(0..1_000),
            max_runs: 100
          ) do
      with_reminder = run(Visits, %{reminder?: true}, subject, replication_id)
      without_reminder = run(Visits, %{reminder?: false}, subject, replication_id)

      assert with_reminder.draws == without_reminder.draws
    end
  end

  property "the draws are the Identity draws of the declared streams" do
    check all(
            subject <- string(:alphanumeric, min_length: 1, max_length: 24),
            replication_id <- integer(0..1_000),
            max_runs: 50
          ) do
      {_features, draws} = run(RecordsDraws, %{any: 1}, subject, replication_id)

      assert draws == %{
               "s" =>
                 Identity.draw(
                   subject: subject,
                   random_stream_id: "s",
                   replication_id: replication_id
                 )
             }
    end
  end

  test "the outcome depends on the plan: one assignment changes the distribution, not the streams" do
    n = 2_000

    rate = fn features ->
      Enum.count(0..(n - 1), fn rep -> run(Visits, features, "visit-1", rep).no_show? end) / n
    end

    with_reminder = rate.(%{reminder?: true})
    without_reminder = rate.(%{reminder?: false})

    assert_in_delta with_reminder, 0.05, 0.03
    assert_in_delta without_reminder, 0.5, 0.05

    # Paired on the same draws: every no-show with a reminder is also a
    # no-show without one, because 0.05 < 0.5 on the same number.
    for rep <- 0..(n - 1) do
      if run(Visits, %{reminder?: true}, "visit-1", rep).no_show? do
        assert run(Visits, %{reminder?: false}, "visit-1", rep).no_show?
      end
    end
  end

  test "the same features, subject and replication always give the same outcome" do
    assert run(Visits, %{reminder?: true}, "visit-1", 3) ==
             run(Visits, %{reminder?: true}, "visit-1", 3)
  end

  test "a different subject or replication reads different draws" do
    base = run(Visits, %{reminder?: true}, "visit-1", 0).draws
    refute base == run(Visits, %{reminder?: true}, "visit-2", 0).draws
    refute base == run(Visits, %{reminder?: true}, "visit-1", 1).draws
  end

  describe "refusals" do
    test "a candidate id is refused as an input, never silently ignored" do
      assert_raise ArgumentError, ~r/candidate_id/, fn ->
        Outcome.simulate(Visits, %{reminder?: true},
          subject: "visit-1",
          replication_id: 0,
          candidate_id: "a"
        )
      end
    end

    test "a missing subject or replication is refused, never defaulted" do
      assert_raise ArgumentError, ~r/subject/, fn ->
        Outcome.simulate(Visits, %{reminder?: true}, replication_id: 0)
      end

      assert_raise ArgumentError, ~r/replication_id/, fn ->
        Outcome.simulate(Visits, %{reminder?: true}, subject: "visit-1")
      end
    end

    test "a model with no streams or duplicate streams is refused" do
      for model <- [NoStreams, DuplicateStreams] do
        assert_raise ArgumentError, ~r/streams\/0/, fn -> run(model, %{}, "visit-1", 0) end
      end
    end

    test "a module that is not an outcome model is refused" do
      assert_raise ArgumentError, ~r/not an outcome model/, fn ->
        run(Module.concat([String]), %{}, "visit-1", 0)
      end

      assert_raise ArgumentError, ~r/not an outcome model/, fn ->
        run(:no_such_module, %{}, "v", 0)
      end
    end

    test "features that are not a map are refused" do
      assert_raise ArgumentError, ~r/features must be a map/, fn ->
        Outcome.simulate(Visits, opaque(reminder?: true), subject: "visit-1", replication_id: 0)
      end
    end

    test "options that are not a keyword list are refused" do
      assert_raise ArgumentError, ~r/keyword list/, fn ->
        Outcome.simulate(Visits, %{reminder?: true}, opaque(%{subject: "v", replication_id: 0}))
      end
    end
  end
end
