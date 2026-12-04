# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20PollingTest do
  @moduledoc """
  Polling a Bulk 2.0 query job:

    * a job still in progress when the poll limit runs out is a
      `{:error, :job_timeout}`, never read as done — nothing is
      downloaded and nothing lands; the sync fails with a structured
      `Adapters.JobTimeout` carrying what the completed batches achieved;
    * the wait between polls backs off exponentially up to a cap, through
      an injectable sleep;
    * every poll is an API call counted against the source's
      `rate_budget`.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.BudgetExhausted
  alias AshDiscreteBusinessEvents.Adapters.JobTimeout
  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
  alias AshDiscreteBusinessEvents.Adapters.Sync
  alias AshDiscreteBusinessEvents.Dsl.Source
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord

  @moduletag :db

  # A job that answers `:in_progress` for the first `:in_progress_polls`
  # polls (forever when `:infinity`), then `:completed`. Every call goes to
  # the test process.
  defmodule SlowJob do
    @moduledoc false
    @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

    @impl true
    def create_query_job(_conn, _soql, _opts) do
      send(self(), :created)
      {:ok, "750S"}
    end

    @impl true
    def job_state(_conn, _job, _opts) do
      send(self(), :polled)
      polls = Process.get(:polls, 0) + 1
      Process.put(:polls, polls)

      case Process.get(:in_progress_polls) do
        :infinity -> {:ok, :in_progress}
        n when polls <= n -> {:ok, :in_progress}
        _ -> {:ok, :completed}
      end
    end

    @impl true
    def download_results(_conn, _job, _opts) do
      send(self(), :downloaded)
      {:ok, %{records: Process.get(:rows, []), pk_chunked?: false}}
    end
  end

  defmodule Auth do
    @moduledoc false
    def resolve(_source), do: {:ok, %{instance_url: "https://example.invalid", token: "t"}}
  end

  @stream %Source.Stream{name: :polling_account, select: "SELECT Id, SystemModstamp FROM Account"}

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)
    :ok
  end

  defp source(budget \\ []), do: %Source{name: :salesforce, region: :us, rate_budget: budget}

  defp sleeper do
    test = self()
    fn ms -> send(test, {:slept, ms}) end
  end

  defp slept do
    receive do
      {:slept, ms} -> [ms | slept()]
    after
      0 -> []
    end
  end

  defp count(message, n \\ 0) do
    receive do
      ^message -> count(message, n + 1)
    after
      0 -> n
    end
  end

  defp fetch(in_progress_polls, opts \\ []) do
    Process.put(:in_progress_polls, in_progress_polls)

    SalesforceBulk20.fetch_batch(
      Keyword.get(opts, :source, source()),
      @stream,
      %{},
      nil,
      Keyword.merge([transport: SlowJob, sleep: sleeper()], opts)
    )
  end

  defp row(id, minute) do
    %{
      "Id" => id,
      "SystemModstamp" =>
        ~U[2026-03-01 09:00:00.000Z] |> DateTime.add(minute, :minute) |> DateTime.to_iso8601()
    }
  end

  describe "a job that never completes" do
    test "is a job timeout once the poll limit runs out — never downloaded as if done" do
      assert {:error, :job_timeout} = fetch(:infinity, max_polls: 4)

      assert count(:polled) == 4
      assert count(:downloaded) == 0
    end

    test "the sync fails with a structured JobTimeout and lands nothing" do
      Process.put(:in_progress_polls, :infinity)
      id = Observations.external_id()
      Process.put(:rows, [row(id, 0)])

      assert {:error, %JobTimeout{} = timeout} =
               Sync.run(
                 source: source(),
                 stream: @stream,
                 source_record: SourceRecord,
                 cursor: %{"SystemModstamp" => "2026-03-01T08:00:00.000Z"},
                 transport: SlowJob,
                 auth_provider: Auth,
                 adapter: SalesforceBulk20,
                 adapter_opts: [sleep: sleeper(), max_polls: 3]
               )

      assert timeout.reason == :job_timeout
      assert timeout.landed == 0
      assert timeout.batches == 0
      # The cursor to park: the one the run started from.
      assert timeout.cursor == %{"SystemModstamp" => "2026-03-01T08:00:00.000Z"}
      assert Exception.message(timeout) =~ "did not complete"
      assert count(:downloaded) == 0
      assert Observations.history(id, :polling_account) == []
    end
  end

  describe "waiting between polls" do
    test "backs off exponentially up to the cap, and never sleeps before the first poll" do
      assert {:error, :job_timeout} =
               fetch(:infinity, max_polls: 6, poll_backoff: {100, 500})

      # Six polls, five waits between them: none after the last.
      assert slept() == [100, 200, 400, 500, 500]
    end

    test "a job that completes stops polling and downloads once" do
      Process.put(:rows, [row("001P00000000001", 0)])
      assert {:ok, batch} = fetch(2, poll_backoff: {10, 1_000})

      assert slept() == [10, 20]
      assert count(:polled) == 3
      assert count(:downloaded) == 1
      assert [%{"Id" => "001P00000000001"}] = batch.records
    end

    test "the default backoff starts at a second and is capped" do
      assert {:error, :job_timeout} = fetch(:infinity, max_polls: 8)
      waits = slept()

      assert hd(waits) == 1_000
      assert waits == Enum.sort(waits)
      assert Enum.max(waits) <= 30_000
    end
  end

  describe "the rate budget" do
    test "every poll is an API call: create + each poll + the download" do
      Process.put(:rows, [])
      assert {:ok, batch} = fetch(3)

      # 1 create + 4 polls (three in progress, one completed) + 1 download.
      assert batch.api_calls_used == 6
    end

    test "polls that would overspend the budget fail the batch with BudgetExhausted" do
      # Budget 4: the create and three polls; the fourth poll is refused.
      assert {:error, %BudgetExhausted{} = exhausted} =
               fetch(:infinity, source: source(daily: 4), max_polls: 50)

      assert count(:polled) == 3
      assert count(:downloaded) == 0
      assert exhausted.calls_used == 4
    end

    test "the calls already spent this run count too" do
      assert {:error, %BudgetExhausted{}} =
               fetch(0, source: source(daily: 10), api_calls_used: 9)

      # Room for the create (10th call); none left for the first poll.
      assert count(:created) == 1
      assert count(:polled) == 0
    end
  end
end
