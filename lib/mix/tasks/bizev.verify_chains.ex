# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Bizev.VerifyChains do
  @moduledoc """
  Verifies the per-region hash chains of a ledger emitted by the
  `:ledger` macro (and, via the same run, its simulation twin).

      mix bizev.verify_chains --resource MyApp.Ledger
      mix bizev.verify_chains --resource MyApp.Ledger --region us
      mix bizev.verify_chains --resource MyApp.Ledger --json

  Exits non-zero if any region's chain reports findings, and for a
  `--region` the ledger holds no rows for: a misspelled region must not
  read as a clean chain. `--resource` is required; the repo and table come
  from the resource's own `postgres` declaration.
  The twin's table is verified by the same run (`verify_all`
  walks both), because a chain that is clean on the real ledger while the
  simulation ledger drifts is exactly the kind of quiet divergence the
  twin exists to prevent.
  """

  use Mix.Task

  alias AshDiscreteBusinessEvents.Ledger.VerifyChains

  @shortdoc "Verify the ledger's per-region hash chains"
  @impl Mix.Task
  def run(args) do
    {opts, _argv} =
      OptionParser.parse!(args, strict: [resource: :string, region: :string, json: :boolean])

    resource_name =
      opts[:resource] ||
        raise OptionParser.ParseError,
              "missing required option --resource (the ledger module to verify)"

    # Names resolve after the application is up: before it, its modules
    # (and the regions they declare) may not be loaded.
    Mix.Task.run("app.start", [])
    resource = resource!(resource_name)

    results =
      case opts[:region] do
        nil -> VerifyChains.verify_all(resource)
        region -> [verify_region!(resource, region)]
      end

    if opts[:json] do
      Mix.shell().info(Jason.encode!(results, pretty: true))
    else
      Enum.each(results, &report_region/1)
    end

    if VerifyChains.clean?(results) do
      :ok
    else
      Mix.raise("chain verification found integrity findings")
    end
  end

  defp resource!(name) do
    resource = Module.concat([name])

    case Code.ensure_loaded(resource) do
      {:module, ^resource} -> resource
      {:error, reason} -> Mix.raise("could not load #{name} (#{reason})")
    end
  end

  # A misspelled region has no rows, and nothing checked is not a clean chain.
  defp verify_region!(resource, region) do
    case VerifyChains.verify(resource, region) do
      %{checked: 0, skipped_unchained_prefix: 0} ->
        Mix.raise("no rows in region #{inspect(region)}: nothing to verify")

      result ->
        result
    end
  end

  defp report_region(result) do
    status = if result.findings == [], do: "OK", else: "BROKEN"

    Mix.shell().info(
      "#{status}  region #{inspect(result.region)}: #{result.checked} checked" <>
        skip_note(result.skipped_unchained_prefix)
    )

    Enum.each(result.findings, &report_finding/1)
  end

  defp report_finding(finding) do
    Mix.shell().info(
      "      #{finding.problem} at sequence #{finding.sequence} " <>
        "(#{inspect(finding.event_kind)})"
    )
  end

  defp skip_note(0), do: ""
  defp skip_note(n), do: " (#{n} unchained prefix rows skipped)"
end
