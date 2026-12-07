# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.ResourceKindTest do
  @moduledoc "Which `AshDiscreteBusinessEvents.Resources` macro built a resource."

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Fixtures
  alias AshDiscreteBusinessEvents.Info

  doctest AshDiscreteBusinessEvents.Info

  @macro_kinds [
    source_record: Fixtures.SourceRecord,
    ledger: Fixtures.Ledger,
    mapping_version: Fixtures.MappingVersion
  ]

  for {kind, module} <- @macro_kinds do
    test "#{kind} round-trips" do
      assert Info.resource_kind(unquote(module)) == unquote(kind)
      assert unquote(module).__ash_business_events_kind__() == unquote(kind)
    end
  end

  test "the options form of :source_record answers :source_record" do
    quoted =
      quote do
        defmodule AshDiscreteBusinessEvents.ResourceKindTest.RawRecord do
          use Ash.Resource,
            data_layer: AshPostgres.DataLayer,
            validate_domain_inclusion?: false

          use AshDiscreteBusinessEvents.Resources, {:source_record, table: "raw_records"}

          postgres do
            table "raw_records"
            repo AshDiscreteBusinessEvents.Test.Repo
            migrate? false
          end
        end
      end

    ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_quoted(quoted) end)

    assert Info.resource_kind(AshDiscreteBusinessEvents.ResourceKindTest.RawRecord) ==
             :source_record
  end

  test "a host-based ledger and the ledger's simulation twin answer :ledger" do
    assert Info.resource_kind(Fixtures.HostBasedLedger) == :ledger
    assert Info.resource_kind(Module.concat(Fixtures.Ledger, SimulationEvent)) == :ledger
  end

  test "every macro kind the package defines is covered here" do
    source = File.read!("lib/ash_discrete_business_events/resources.ex")

    defined =
      ~r/def __ash_business_events_kind__, do: :(\w+)/
      |> Regex.scan(source, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.sort()

    assert defined == @macro_kinds |> Keyword.keys() |> Enum.map(&to_string/1) |> Enum.sort()
  end

  test "a resource not built by a macro answers nil" do
    assert Info.resource_kind(Fixtures.RegionMembership) == nil
  end

  test "a module that is not a resource answers nil" do
    assert Info.resource_kind(Enum) == nil
  end

  test "a module that is not compiled answers nil" do
    assert Info.resource_kind(AshDiscreteBusinessEvents.Fixtures.NoSuchModule) == nil
  end

  test "anything that is not a module answers nil" do
    assert Info.resource_kind(nil) == nil
    assert Info.resource_kind("AshDiscreteBusinessEvents.Fixtures.Ledger") == nil
    assert Info.resource_kind(%{}) == nil
  end
end
