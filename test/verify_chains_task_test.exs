# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Bizev.VerifyChainsTest do
  @moduledoc """
  `mix bizev.verify_chains` as documented: the ledger by its module name,
  one region or all of them, and a refusal for names it does not know.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias AshDiscreteBusinessEvents.Fixtures.LedgerEvents
  alias Mix.Tasks.Bizev.VerifyChains

  @moduletag :db

  @ledger "AshDiscreteBusinessEvents.Fixtures.Ledger"

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)
    LedgerEvents.record!()
    :ok
  end

  test "takes the ledger by its module name" do
    output = capture_io(fn -> assert VerifyChains.run(["--resource", @ledger]) == :ok end)
    assert output =~ "OK  region :us"
  end

  test "takes one region" do
    args = ["--resource", @ledger, "--region", "us", "--json"]
    output = capture_io(fn -> assert VerifyChains.run(args) == :ok end)
    assert [%{"region" => "us", "findings" => []}] = Jason.decode!(output)
  end

  test "refuses a region with no rows, instead of reporting it clean" do
    # One no code names, a typo that is an atom all the same, and a real region
    # the ledger holds nothing for.
    for region <- ~w(atlantis_region use ca) do
      assert_raise Mix.Error, ~r/no rows in region "#{region}"/, fn ->
        VerifyChains.run(["--resource", @ledger, "--region", region])
      end
    end
  end

  test "refuses a module that does not exist" do
    assert_raise Mix.Error, ~r/could not load MyApp.NoSuchLedger/, fn ->
      VerifyChains.run(["--resource", "MyApp.NoSuchLedger"])
    end
  end
end
