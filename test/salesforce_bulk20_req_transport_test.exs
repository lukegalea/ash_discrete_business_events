# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20ReqTransportTest do
  @moduledoc """
  The live Bulk 2.0 wiring, driven through the adapter against a
  scripted `Req` adapter (no network): the job is created with the
  operation and the SOQL, polled until `JobComplete`, and its results
  are downloaded page by page along `Sforce-Locator`, each page parsed
  as quoted CSV.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.ReqTransport
  alias AshDiscreteBusinessEvents.Dsl.Source

  @conn %{instance_url: "https://example.invalid", token: "synthetic-token"}
  @jobs "/services/data/v62.0/jobs/query"

  # The org, scripted as a Req adapter: every request goes to the test
  # process, the job walks through the states the test set, and the
  # results come in two pages.
  defmodule Org do
    @moduledoc false
    @jobs "/services/data/v62.0/jobs/query"

    def run(request) do
      send(self(), {:request, request})
      query = URI.decode_query(request.url.query || "")
      {request, respond(request.method, request.url.path, query)}
    end

    defp respond(:post, @jobs, _query), do: json(%{"id" => "750J", "state" => "UploadComplete"})

    defp respond(:get, @jobs <> "/750J", _query) do
      [state | rest] = Process.get(:job_states)
      Process.put(:job_states, if(rest == [], do: [state], else: rest))
      json(%{"id" => "750J", "state" => state})
    end

    defp respond(:get, @jobs <> "/750J/results", %{"locator" => "page2"}) do
      csv(
        ~s("Id","Name","SystemModstamp"\n"001B","Line one\nline two","2026-03-01T09:01:00.000Z"\n),
        "null"
      )
    end

    defp respond(:get, @jobs <> "/750J/results", _query) do
      csv(
        ~s("Id","Name","SystemModstamp"\n"001A","Acme, ""North"" Inc.","2026-03-01T09:00:00.000Z"\n),
        "page2"
      )
    end

    defp json(body) do
      Req.Response.new(
        status: 200,
        headers: %{"content-type" => ["application/json"]},
        body: Jason.encode!(body)
      )
    end

    defp csv(body, locator) do
      Req.Response.new(
        status: 200,
        headers: %{"content-type" => ["text/csv"], "sforce-locator" => [locator]},
        body: body
      )
    end
  end

  @source %Source{name: :salesforce, region: :us, rate_budget: []}
  @stream %Source.Stream{name: :account, select: "SELECT Id, Name, SystemModstamp FROM Account"}

  defp org(states) do
    Process.put(:job_states, states)
    Org
  end

  defp fetch(states, opts \\ []) do
    SalesforceBulk20.fetch_batch(
      @source,
      @stream,
      @conn,
      %{"SystemModstamp" => "2026-02-28T00:00:00.000+0000"},
      Keyword.merge(
        [transport: ReqTransport, req_opts: [adapter: org(states)], sleep: fn _ms -> :ok end],
        opts
      )
    )
  end

  test "creates the job, polls it to completion and reads every result page" do
    assert {:ok, batch} = fetch(["UploadComplete", "InProgress", "JobComplete"])

    assert batch.records == [
             %{
               "Id" => "001A",
               "Name" => ~s(Acme, "North" Inc.),
               "SystemModstamp" => "2026-03-01T09:00:00.000Z"
             },
             %{
               "Id" => "001B",
               "Name" => "Line one\nline two",
               "SystemModstamp" => "2026-03-01T09:01:00.000Z"
             }
           ]

    assert batch.complete?
    # The largest stamp less the stream's default 300 s lookback.
    assert batch.next_cursor == %{"SystemModstamp" => "2026-03-01T08:56:00.000Z"}

    # Two pages: the extra download is accounted, and so is every poll
    # (1 create + 3 polls + 3 downloads).
    assert batch.pk_chunked?
    assert batch.api_calls_used == 7

    assert_received {:request, create}
    assert create.method == :post
    assert Req.Request.get_header(create, "authorization") == ["Bearer synthetic-token"]

    assert Jason.decode!(IO.iodata_to_binary(create.body)) == %{
             "operation" => "query",
             "query" =>
               "SELECT Id, Name, SystemModstamp FROM Account " <>
                 "WHERE (SystemModstamp > 2026-02-28T00:00:00.000Z) ORDER BY SystemModstamp, Id"
           }

    # Three polls: UploadComplete and InProgress are not done yet.
    for _poll <- 1..3 do
      assert_received {:request, %{method: :get, url: %{path: @jobs <> "/750J"}}}
    end

    assert_received {:request, %{url: %{path: @jobs <> "/750J/results", query: nil}}}
    assert_received {:request, %{url: %{path: @jobs <> "/750J/results", query: "locator=page2"}}}
    refute_received {:request, _}
  end

  test "a queryAll stream creates a queryAll job" do
    stream = %{
      @stream
      | query_all: true,
        select: "SELECT Id, IsDeleted, SystemModstamp FROM Task"
    }

    assert {:error, _no_deletion_flag_in_rows} =
             SalesforceBulk20.fetch_batch(@source, stream, @conn, nil,
               transport: ReqTransport,
               req_opts: [adapter: org(["JobComplete"])]
             )

    assert_received {:request, create}
    assert %{"operation" => "queryAll"} = Jason.decode!(IO.iodata_to_binary(create.body))
  end

  test "a failed or aborted job is a failed batch" do
    assert {:error, :job_failed} = fetch(["InProgress", "Failed"])
    assert {:error, :job_failed} = fetch(["Aborted"])
  end
end
