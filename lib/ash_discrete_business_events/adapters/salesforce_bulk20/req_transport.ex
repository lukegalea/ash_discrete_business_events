# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ast-forks/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.ReqTransport do
  @moduledoc """
  The live Bulk 2.0 wiring over `Req`: create the query job, poll its
  state, download its results.

  **Not yet exercised against a live org** — CI runs the adapter against
  fixture transports and this module against a scripted `Req` adapter
  (§8: production Salesforce connects only after the fixture path is
  boring).

    * `create_query_job/3` — `POST /jobs/query` with the operation
      (`query`, or `queryAll` for `operation: :query_all`) and the SOQL.
    * `job_state/3` — `GET /jobs/query/<id>`: `JobComplete` is done,
      `UploadComplete` and `InProgress` are not yet, `Aborted` and
      `Failed` are a failed job.
    * `download_results/3` — `GET /jobs/query/<id>/results`, following
      the `Sforce-Locator` header page by page until it reads `null`
      (`max_records:` sets `maxRecords` per page). Every page is an RFC
      4180 CSV result set with its own header row, parsed by
      `AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV`; a result
      of more than one page reports `pk_chunked?: true` (the adapter
      accounts the extra downloads).

  `opts[:req_opts]` is merged into every request (timeouts, a test
  adapter). Each callback's requests are accounted by the adapter
  against the source's `rate_budget`.
  """

  @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV

  @api_version "v62.0"
  @default_timeout 30_000

  @impl true
  def create_query_job(%{instance_url: url, token: token}, soql, opts) do
    case request(:post, jobs_url(url), token, opts,
           json: %{operation: operation(opts), query: soql}
         ) do
      {:ok, %{status: 200, body: %{"id" => id}}} -> {:ok, id}
      {:ok, %{status: status, body: body}} -> {:error, {:job_create_failed, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  # `:query_all` also returns deleted and archived rows; anything else is
  # the plain `query` (the default).
  defp operation(opts) do
    case Keyword.get(opts, :operation) do
      :query_all -> "queryAll"
      _ -> "query"
    end
  end

  @impl true
  def job_state(%{instance_url: url, token: token}, job_id, opts) do
    case request(:get, "#{jobs_url(url)}/#{job_id}", token, opts, []) do
      {:ok, %{status: 200, body: %{"state" => state}}} -> decode_state(state)
      {:ok, %{status: status, body: body}} -> {:error, {:job_state_failed, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def download_results(%{instance_url: url, token: token}, job_id, opts) do
    download_pages("#{jobs_url(url)}/#{job_id}/results", token, opts, nil, [])
  end

  defp download_pages(results_url, token, opts, locator, pages) do
    params =
      Enum.reject(
        [locator: locator, maxRecords: Keyword.get(opts, :max_records)],
        fn {_key, value} -> is_nil(value) end
      )

    # The body stays raw: Req would decode text/csv itself when the host
    # happens to have a CSV library loaded.
    case request(:get, results_url, token, opts,
           params: params,
           headers: [accept: "text/csv"],
           decode_body: false
         ) do
      {:ok, %{status: 200, body: csv} = response} when is_binary(csv) ->
        case CSV.parse(csv) do
          {:ok, rows} -> next_page(results_url, token, opts, response, [rows | pages])
          {:error, reason} -> {:error, {:malformed_results, reason}}
        end

      {:ok, %{status: status, body: body}} ->
        {:error, {:download_failed, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp next_page(results_url, token, opts, response, pages) do
    case Req.Response.get_header(response, "sforce-locator") do
      [locator | _] when locator not in ["", "null"] ->
        download_pages(results_url, token, opts, locator, pages)

      _last_page ->
        records = pages |> Enum.reverse() |> Enum.concat()
        {:ok, %{records: records, pk_chunked?: length(pages) > 1}}
    end
  end

  defp jobs_url(url), do: "#{url}/services/data/#{@api_version}/jobs/query"

  defp decode_state("JobComplete"), do: {:ok, :completed}
  defp decode_state("UploadComplete"), do: {:ok, :in_progress}
  defp decode_state("InProgress"), do: {:ok, :in_progress}
  defp decode_state("Aborted"), do: {:error, :job_failed}
  defp decode_state("Failed"), do: {:error, :job_failed}
  defp decode_state(other), do: {:error, {:unknown_job_state, other}}

  defp request(method, url, token, opts, request_opts) do
    [
      method: method,
      url: url,
      auth: {:bearer, token},
      receive_timeout: @default_timeout,
      retry: false
    ]
    |> Keyword.merge(request_opts)
    |> Keyword.merge(Keyword.get(opts, :req_opts, []))
    |> Req.request()
  end
end
