# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.ColdVmReadTest do
  @moduledoc """
  Stored rows are readable by a VM that has written nothing.

  A stored region, source, stream or event kind is text, and reading it
  back needs its atom to exist already. In a VM that loads modules on
  demand, the atom appears only once a module naming it is loaded. This
  suite loads every fixture up front, so each case runs in a VM of its
  own, which loads nothing but the resource under test.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Test.Repo

  @moduletag :db

  @script Path.expand("support/cold_vm_read.exs", __DIR__)

  @ledger_row """
  INSERT INTO ledger_events
    (record_id, occurred_at, resource, action, action_type, region, residency_tag,
     subject_type, subject_external_id, subject_stream, observed_at, provenance)
  VALUES
    ('cold-1', now(), 'bizev.event', 'opportunity_stage_changed', 'create', 'us', 'us',
     'crm.opportunity', 'cold-1', 'opportunity', now(), '{}')
  """

  @source_row """
  INSERT INTO source_records
    (source, stream, external_id, region, residency_tag, raw_payload, source_metadata,
     fetched_at, valid_at)
  VALUES
    ('salesforce', 'opportunity', 'cold-1', 'us', 'us', '{}', '{"sync_run": "cold-run"}',
     now(), tstzrange(now() - interval '1 day', NULL))
  """

  @mapping_row """
  INSERT INTO mapping_versions
    (mapping_name, version_hash, source_name, stream_name, status, artifact,
     inserted_at, updated_at)
  VALUES
    ('opportunity_stage_changed', 'c01dc01d', 'salesforce', 'opportunity', 'active', '{}',
     now(), now())
  """

  test "a ledger event" do
    assert_cold_read(
      resource: "AshDiscreteBusinessEvents.Fixtures.Ledger",
      insert: @ledger_row,
      fields: ~w(action resource region subject_stream),
      names: ~w(opportunity_stage_changed bizev.event us opportunity)
    )
  end

  test "a source record" do
    assert_cold_read(
      resource: "AshDiscreteBusinessEvents.Fixtures.SourceRecord",
      insert: @source_row,
      fields: ~w(source stream region),
      names: ~w(salesforce opportunity us)
    )
  end

  test "the versions a sync run landed" do
    assert_cold_read(
      read: :landed_versions,
      resource: "AshDiscreteBusinessEvents.Fixtures.SourceRecord",
      insert: @source_row,
      fields: ~w(source stream region),
      names: ~w(salesforce opportunity us)
    )
  end

  test "a mapping version" do
    assert_cold_read(
      resource: "AshDiscreteBusinessEvents.Fixtures.MappingVersion",
      insert: @mapping_row,
      fields: ~w(source_name stream_name status),
      names: ~w(salesforce opportunity active)
    )
  end

  defp assert_cold_read(opts) do
    settings =
      opts
      |> Map.new()
      |> Map.put_new(:read, :ash)
      |> Map.put(:repo, Repo)
      |> Map.put(:env, for(app <- [:ash, :ash_discrete_business_events], do: {app, env(app)}))

    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ [@script],
        env: [{"COLD_VM_SETTINGS", settings |> :erlang.term_to_binary() |> Base.encode64()}],
        stderr_to_stdout: true
      )

    assert status == 0, output

    # The premise: at least one of the names was no atom before the read.
    assert [_, cold] = Regex.run(~r/^COLD (.*)$/m, output)
    assert cold != "", "every name was an atom already, so this read proves nothing"

    assert [_, read] = Regex.run(~r/^READ (.*)$/m, output)
    assert String.split(read, ",") == opts[:names]
  end

  # Only what the repo needs: the settings reach the other VM as a term,
  # and every atom in them would exist there before the read.
  defp env(:ash_discrete_business_events), do: [{Repo, Repo.config() |> Keyword.drop([:otp_app])}]
  defp env(:ash), do: [disable_async?: true]
end
