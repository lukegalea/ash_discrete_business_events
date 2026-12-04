# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20QueryAllTest do
  @moduledoc """
  Deleted and archived rows in the Bulk 2.0 adapter: a stream declared
  `query_all true` runs its job as `queryAll` (the default stays
  `query`); a row the source reports as deleted lands as a NEW VERSION of
  its source record with the deletion visible on that version — never a
  hard delete.

  The transport is a double: it records the job it was asked to create
  and serves rows from the test.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20
  alias AshDiscreteBusinessEvents.Adapters.Sync
  alias AshDiscreteBusinessEvents.Dsl.Source
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord
  alias AshDiscreteBusinessEvents.Info
  alias AshDiscreteBusinessEvents.Mappings.Compiler

  @moduletag :db

  defmodule Host.QueryAll do
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :salesforce do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)

        # The default: a plain query.
        stream :account do
          select "SELECT Id, Name, IsDeleted, SystemModstamp FROM Account"
        end

        stream :task do
          select "SELECT Id, Subject, IsDeleted, MasterRecordId, SystemModstamp FROM Task"
          query_all(true)
        end

        # queryAll without the deletion flag: refused at the first sync.
        stream :event do
          select "SELECT Id, Subject, SystemModstamp FROM Event"
          query_all(true)
        end

        # Merges declared: implies queryAll; MasterRecordId checked at compile time.
        stream :account_merges do
          select "SELECT Id, Name, IsDeleted, MasterRecordId, SystemModstamp FROM Account"
          merges(true)
        end
      end

      mapping :task_observed do
        source {:salesforce, :task}

        map(:subject, from: "Subject", type: :string)
        map(:occurred_at, from: "SystemModstamp", type: :utc_datetime_usec)
        decode(:record_state, from: "IsDeleted", cases: %{"true" => "deleted", "false" => "live"})
      end
    end
  end

  # The transport double: the job it was asked for goes to the test
  # process; the rows are whatever the test staged in the process
  # dictionary (the sync runs in the test's own process).
  defmodule Transport do
    @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

    @impl true
    def create_query_job(_conn, soql, opts) do
      send(self(), {:job, soql, Keyword.get(opts, :operation)})
      {:ok, "job-1"}
    end

    @impl true
    def job_state(_conn, _job, _opts), do: {:ok, :completed}

    @impl true
    def download_results(_conn, _job, _opts) do
      {:ok, %{records: Process.get(:rows, []), pk_chunked?: false}}
    end
  end

  defmodule Auth do
    def resolve(_source), do: {:ok, %{instance_url: "https://example.invalid", token: "t"}}
  end

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)
    :ok
  end

  defp sync(stream_name, rows, fetched_at, opts \\ []) do
    Process.put(:rows, rows)
    source = Info.source(Host.QueryAll, :salesforce)

    Sync.run(
      Keyword.merge(
        [
          source: source,
          stream: Info.stream_of(source, stream_name),
          source_record: SourceRecord,
          cursor: nil,
          fetched_at: fetched_at,
          transport: Transport,
          auth_provider: Auth
        ],
        opts
      )
    )
  end

  defp task_row(id, overrides) do
    Map.merge(
      %{
        "Id" => id,
        "Subject" => "Call back",
        "IsDeleted" => "false",
        "SystemModstamp" => "2026-10-01T14:00:00.000+0000"
      },
      overrides
    )
  end

  describe "the job operation" do
    test "a stream's default is a plain query" do
      assert Info.stream_of(Info.source(Host.QueryAll, :salesforce), :account).query_all == false

      assert {:ok, _} = sync(:account, [], ~U[2026-10-01 15:00:00.000000Z])
      assert_received {:job, soql, :query}
      assert soql =~ "FROM Account"
    end

    test "`query_all true` runs the job as queryAll" do
      assert Info.stream_of(Info.source(Host.QueryAll, :salesforce), :task).query_all == true

      assert {:ok, _} = sync(:task, [], ~U[2026-10-01 15:00:00.000000Z])
      assert_received {:job, soql, :query_all}
      assert soql =~ "FROM Task"
      assert soql =~ "ORDER BY SystemModstamp"
    end
  end

  describe "a deleted row" do
    test "lands as a new version of its source record, deletion visible, nothing erased" do
      id = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      assert {:ok, %{landed: 1, cursor: cursor}} =
               sync(:task, [task_row(id, %{})], ~U[2026-10-01 15:00:00.000000Z])

      # The record is later deleted in the source: the same Id comes back
      # with IsDeleted true and the deletion's SystemModstamp.
      deleted =
        task_row(id, %{"IsDeleted" => "true", "SystemModstamp" => "2026-10-02T09:30:00.000+0000"})

      assert {:ok, %{landed: 1}} =
               sync(:task, [deleted], ~U[2026-10-02 10:00:00.000000Z], cursor: cursor)

      # Two versions of ONE identity — the live one is still there, closed
      # at the instant the deletion was observed.
      assert [live, gone] = Observations.history(id, :task)
      assert live.raw_payload["IsDeleted"] == "false"
      assert gone.raw_payload["IsDeleted"] == "true"
      assert live.id == gone.id
      assert live.valid_at.upper == gone.valid_at.lower
      assert gone.valid_at.upper == :unbound or is_nil(gone.valid_at.upper)

      # As-of reads tell the story: alive on Oct 1, deleted on Oct 2.
      assert SourceRecord.at!(:salesforce, :task, id, :us, ~U[2026-10-01 16:00:00.000000Z]).raw_payload[
               "IsDeleted"
             ] == "false"

      assert SourceRecord.at!(:salesforce, :task, id, :us, ~U[2026-10-02 11:00:00.000000Z]).raw_payload[
               "IsDeleted"
             ] == "true"
    end

    test "a mapping reads the deletion off the version" do
      mapping = Info.mapping(Host.QueryAll, :task_observed)
      {artifact, _hash} = Compiler.compile(mapping)

      assert {:ok, %{data: %{"record_state" => "live"}}} =
               Compiler.run(artifact, task_row("00T1", %{}))

      assert {:ok, %{data: %{"record_state" => "deleted"}}} =
               Compiler.run(artifact, task_row("00T1", %{"IsDeleted" => "true"}))
    end

    test "a re-observed deletion is a no-op, not a second version" do
      id = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")
      deleted = task_row(id, %{"IsDeleted" => "true"})

      assert {:ok, %{landed: 1}} = sync(:task, [deleted], ~U[2026-10-01 15:00:00.000000Z])
      assert {:ok, %{landed: 0}} = sync(:task, [deleted], ~U[2026-10-01 15:00:00.000000Z])
      assert [_one] = Observations.history(id, :task)
    end

    test "carries the standard deletion marker; live and restored versions do not" do
      id = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      assert {:ok, %{cursor: cursor}} =
               sync(:task, [task_row(id, %{})], ~U[2026-10-01 15:00:00.000000Z], sync_run: 7)

      deleted =
        task_row(id, %{"IsDeleted" => "true", "SystemModstamp" => "2026-10-02T09:30:00.000+0000"})

      assert {:ok, %{cursor: cursor}} =
               sync(:task, [deleted], ~U[2026-10-02 10:00:00.000000Z],
                 cursor: cursor,
                 sync_run: 8
               )

      # Undeleted from the recycle bin.
      restored =
        task_row(id, %{"IsDeleted" => "false", "SystemModstamp" => "2026-10-03T09:30:00.000+0000"})

      assert {:ok, _} =
               sync(:task, [restored], ~U[2026-10-03 10:00:00.000000Z], cursor: cursor)

      assert [live, gone, back] = Observations.history(id, :task)
      refute Map.has_key?(live.source_metadata, "deleted")
      assert gone.source_metadata["deleted"] == true
      assert gone.source_metadata["sync_run"] == 8
      refute Map.has_key?(back.source_metadata, "deleted")

      # The source's own flag stays in the payload as sent.
      assert gone.raw_payload["IsDeleted"] == "true"
    end

    test "a merged row stamps both markers; a plain delete only `deleted`; a restored one neither" do
      id = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")
      survivor = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      assert {:ok, %{cursor: cursor}} =
               sync(:task, [task_row(id, %{})], ~U[2026-10-01 15:00:00.000000Z])

      merged =
        task_row(id, %{
          "IsDeleted" => "true",
          "MasterRecordId" => survivor,
          "SystemModstamp" => "2026-10-02T09:30:00.000+0000"
        })

      assert {:ok, %{cursor: cursor}} =
               sync(:task, [merged], ~U[2026-10-02 10:00:00.000000Z], cursor: cursor)

      restored =
        task_row(id, %{
          "IsDeleted" => "false",
          "MasterRecordId" => "",
          "SystemModstamp" => "2026-10-03T09:30:00.000+0000"
        })

      assert {:ok, _} = sync(:task, [restored], ~U[2026-10-03 10:00:00.000000Z], cursor: cursor)

      assert [live, gone, back] = Observations.history(id, :task)
      refute Map.has_key?(live.source_metadata, "merged_into")
      assert gone.source_metadata["deleted"] == true
      assert gone.source_metadata["merged_into"] == survivor
      refute Map.has_key?(back.source_metadata, "deleted")
      refute Map.has_key?(back.source_metadata, "merged_into")

      # The raw payload is untouched.
      assert gone.raw_payload["MasterRecordId"] == survivor
      assert gone.raw_payload["IsDeleted"] == "true"
    end

    test "a plain delete, or a delete with an empty MasterRecordId, stamps only `deleted`" do
      plain = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")
      empty = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      assert {:ok, %{landed: 2}} =
               sync(
                 :task,
                 [
                   task_row(plain, %{"IsDeleted" => "true"}),
                   task_row(empty, %{"IsDeleted" => "true", "MasterRecordId" => ""})
                 ],
                 ~U[2026-10-02 10:00:00.000000Z]
               )

      for id <- [plain, empty] do
        assert [gone] = Observations.history(id, :task)
        assert gone.source_metadata["deleted"] == true
        refute Map.has_key?(gone.source_metadata, "merged_into")
      end
    end

    test "a live row carrying a MasterRecordId is not a merge" do
      id = "00T" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      assert {:ok, %{landed: 1}} =
               sync(
                 :task,
                 [task_row(id, %{"MasterRecordId" => "00T1"})],
                 ~U[2026-10-02 10:00:00.000000Z]
               )

      assert [live] = Observations.history(id, :task)
      refute Map.has_key?(live.source_metadata, "deleted")
      refute Map.has_key?(live.source_metadata, "merged_into")
    end

    test "Bulk 2.0 reads the survivor off MasterRecordId of a deleted row only" do
      stream = Info.stream_of(Info.source(Host.QueryAll, :salesforce), :task)
      deleted = %{"IsDeleted" => "true"}

      assert SalesforceBulk20.merged_into(stream, Map.put(deleted, "MasterRecordId", "00T9")) ==
               "00T9"

      assert SalesforceBulk20.merged_into(stream, Map.put(deleted, "MasterRecordId", "")) == nil
      assert SalesforceBulk20.merged_into(stream, Map.put(deleted, "MasterRecordId", nil)) == nil
      assert SalesforceBulk20.merged_into(stream, deleted) == nil

      assert SalesforceBulk20.merged_into(stream, %{
               "IsDeleted" => "false",
               "MasterRecordId" => "00T9"
             }) == nil
    end

    test "Bulk 2.0 reads a deletion off IsDeleted, as the CSV or as a boolean" do
      stream = Info.stream_of(Info.source(Host.QueryAll, :salesforce), :task)
      assert SalesforceBulk20.deleted?(stream, %{"IsDeleted" => "true"})
      assert SalesforceBulk20.deleted?(stream, %{"IsDeleted" => "TRUE"})
      assert SalesforceBulk20.deleted?(stream, %{"IsDeleted" => true})
      refute SalesforceBulk20.deleted?(stream, %{"IsDeleted" => "false"})
      refute SalesforceBulk20.deleted?(stream, %{"IsDeleted" => ""})
      refute SalesforceBulk20.deleted?(stream, %{"Id" => "00T1"})
    end
  end

  describe "a queryAll stream that does not select the deletion flag" do
    test "is refused before anything lands: a deleted row must never look live" do
      id = "00U" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      row = %{
        "Id" => id,
        "Subject" => "Kickoff",
        "SystemModstamp" => "2026-10-01T14:00:00.000+0000"
      }

      assert {:error, %RuntimeError{message: message}} =
               sync(:event, [row], ~U[2026-10-01 15:00:00.000000Z])

      assert message =~ "runs as queryAll"
      assert message =~ "IsDeleted"
      assert Observations.history(id, :event) == []
    end
  end

  describe "a stream declaring `merges true`" do
    test "runs as queryAll without declaring it, and lands a merged row as a merge" do
      stream = Info.stream_of(Info.source(Host.QueryAll, :salesforce), :account_merges)
      assert {stream.merges, stream.query_all} == {true, false}

      id = "001" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")
      survivor = "001" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      merged =
        task_row(id, %{"Name" => "Acme", "IsDeleted" => "true", "MasterRecordId" => survivor})

      assert {:ok, %{landed: 1}} =
               sync(:account_merges, [merged], ~U[2026-10-01 15:00:00.000000Z])

      assert_received {:job, _soql, :query_all}
      assert [gone] = Observations.history(id, :account_merges)
      assert gone.source_metadata["deleted"] == true
      assert gone.source_metadata["merged_into"] == survivor
    end

    test "refuses a batch whose rows lack the MasterRecordId key, before anything lands" do
      id = "001" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0")

      # Say the field came back under another casing: a merge would land
      # as a plain deletion.
      merged = task_row(id, %{"IsDeleted" => "true", "masterrecordid" => "001X"})

      assert {:error, %RuntimeError{message: message}} =
               sync(:account_merges, [merged], ~U[2026-10-01 15:00:00.000000Z])

      assert message =~ "declares `merges true` but its rows carry no `MasterRecordId`"
      assert Observations.history(id, :account_merges) == []
    end

    test "whose select omits MasterRecordId fails compilation" do
      assert_raise Spark.Error.DslError,
                   ~r/stream :account declares `merges true` but its `select` omits `MasterRecordId`/,
                   fn ->
                     defmodule Host.MergesWithoutField do
                       use AshDiscreteBusinessEvents,
                         domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

                       business_events do
                         source :salesforce do
                           adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
                           region(:us)

                           stream :account do
                             select "SELECT Id, IsDeleted, SystemModstamp FROM Account"
                             query_all(true)
                             merges(true)
                           end
                         end
                       end
                     end
                   end
    end

    test "whose select names MasterRecordId in another case fails compilation" do
      assert_raise Spark.Error.DslError, ~r/omits `MasterRecordId` \(exactly so cased\)/, fn ->
        defmodule Host.MergesFieldCase do
          use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

          business_events do
            source :salesforce do
              adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
              region(:us)

              stream :account do
                select "SELECT Id, IsDeleted, masterRecordId, SystemModstamp FROM Account"
                merges(true)
              end
            end
          end
        end
      end
    end

    test "on an adapter that cannot report merges fails compilation" do
      assert_raise Spark.Error.DslError, ~r/cannot report merges/, fn ->
        defmodule Host.MergesWithoutAdapterSupport do
          use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

          business_events do
            source :stub do
              adapter(AshDiscreteBusinessEvents.Fixtures.StubAdapter)
              region(:us)

              stream :account do
                select "SELECT Id, MasterRecordId, SystemModstamp FROM Account"
                query_all(true)
                merges(true)
              end
            end
          end
        end
      end
    end

    test "Bulk 2.0 reads the select's field list, exactly cased; without the flag, no check" do
      merges = %Source.Stream{name: :account, merges: true}

      for select <- [
            "SELECT Id, IsDeleted, MasterRecordId, SystemModstamp FROM Account",
            "SELECT Id,MasterRecordId,SystemModstamp FROM Account",
            "select Id, IsDeleted,\n  MasterRecordId\nfrom Account"
          ] do
        assert SalesforceBulk20.stream_problems(%{merges | select: select}) == [], select
      end

      for select <- [
            "SELECT Id, IsDeleted, SystemModstamp FROM Account",
            "SELECT Id,masterrecordid,SystemModstamp FROM Account",
            "SELECT Id, MASTERRECORDID, SystemModstamp FROM Account",
            "SELECT Id, MasterRecordIdX, SystemModstamp FROM Account",
            "SELECT Id, Master.MasterRecordId FROM Account"
          ] do
        assert [problem] = SalesforceBulk20.stream_problems(%{merges | select: select})
        assert problem =~ "omits `MasterRecordId`"
      end

      # A stream without the flag is unchanged: the `:event` and `:task`
      # streams above compile without it, with or without the field.
      for name <- [:event, :task] do
        stream = Info.stream_of(Info.source(Host.QueryAll, :salesforce), name)
        assert stream.merges == false
        assert SalesforceBulk20.stream_problems(stream) == []
      end
    end
  end
end
