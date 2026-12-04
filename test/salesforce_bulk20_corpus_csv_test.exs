# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20CorpusCSVTest do
  @moduledoc """
  The fixture corpus reads its runs through the package's RFC 4180
  parser: a corpus CSV with quoted fields (commas, line breaks, doubled
  quotes, empty and quote-only fields) lands every field intact through
  the corpus transport.

  Synchronous: it points the corpus directory (application env) at a
  temporary corpus.
  """

  use ExUnit.Case, async: false

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.FixtureCorpus
  alias AshDiscreteBusinessEvents.Adapters.Sync
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Info

  @moduletag :db

  defmodule Host.QuotedCorpus do
    @moduledoc false
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :salesforce do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)

        stream :quoted_corpus do
          select "SELECT Id, Name, Description, SystemModstamp FROM Account"
        end
      end
    end
  end

  defmodule Host.MergedCorpus do
    @moduledoc false
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :salesforce do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)

        stream :merged_corpus do
          select "SELECT Id, Name, IsDeleted, MasterRecordId, SystemModstamp FROM Account"
          query_all(true)
        end
      end
    end
  end

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)

    dir =
      Path.join(System.tmp_dir!(), "bizev-quoted-corpus-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    previous = Application.get_env(:ash_discrete_business_events, :fixture_corpus_dir)
    Application.put_env(:ash_discrete_business_events, :fixture_corpus_dir, dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_discrete_business_events, :fixture_corpus_dir, previous),
        else: Application.delete_env(:ash_discrete_business_events, :fixture_corpus_dir)

      File.rm_rf!(dir)
    end)

    start_supervised!(FixtureCorpus.Auth)
    FixtureCorpus.Auth.reset()

    %{dir: dir}
  end

  test "a quoted corpus run lands every field intact", %{dir: dir} do
    prefix = "001" <> String.pad_leading("#{System.unique_integer([:positive])}", 9, "0")

    expected = [
      {"#{prefix}001", "Acme, Inc.", "Line one\r\nline two"},
      {"#{prefix}002", ~s(The "North" site), "Line one\nline two"},
      {"#{prefix}003", "", ~s(")},
      {"#{prefix}004", ~s(""), "plain"}
    ]

    csv =
      "Id,Name,Description,SystemModstamp\r\n" <>
        ~s(#{prefix}001,"Acme, Inc.","Line one\r\nline two",2026-03-01T09:00:00.000+0000\r\n) <>
        ~s(#{prefix}002,"The ""North"" site","Line one\nline two",2026-03-01T09:01:00.000+0000\r\n) <>
        ~s(#{prefix}003,"","""",2026-03-01T09:02:00.000+0000\r\n) <>
        ~s(#{prefix}004,"""""",plain,2026-03-01T09:03:00.000+0000\r\n)

    File.write!(Path.join(dir, "run-quoted.csv"), csv)

    File.write!(
      Path.join(dir, "manifest.json"),
      Jason.encode!(%{
        "runs" => [
          %{"file" => "run-quoted.csv", "rows" => 4, "fetched_at" => "2026-03-02T02:00:00Z"}
        ]
      })
    )

    assert Enum.map(
             FixtureCorpus.read_run("run-quoted.csv"),
             &{&1["Id"], &1["Name"], &1["Description"]}
           ) ==
             expected

    FixtureCorpus.Auth.advance()
    source = Info.source(Host.QuotedCorpus, :salesforce)

    assert {:ok, %{landed: 4}} =
             Sync.run(
               source: source,
               stream: Info.stream_of(source, :quoted_corpus),
               source_record: AshDiscreteBusinessEvents.Fixtures.SourceRecord,
               cursor: nil,
               fetched_at: ~U[2026-03-02 02:00:00.000000Z],
               transport: FixtureCorpus.Transport,
               auth_provider: FixtureCorpus.Auth
             )

    for {id, name, description} <- expected do
      assert [version] = Observations.history(id, :quoted_corpus)
      assert version.raw_payload["Name"] == name
      assert version.raw_payload["Description"] == description
    end
  end

  test "a corpus run expresses a merged row: deleted, with MasterRecordId", %{dir: dir} do
    prefix = "001" <> String.pad_leading("#{System.unique_integer([:positive])}", 9, "0")
    {survivor, merged, deleted} = {"#{prefix}001", "#{prefix}002", "#{prefix}003"}

    File.write!(
      Path.join(dir, "run-merged.csv"),
      "Id,Name,IsDeleted,MasterRecordId,SystemModstamp\n" <>
        "#{survivor},Acme,false,,2026-03-01T09:00:00.000+0000\n" <>
        "#{merged},Acme duplicate,true,#{survivor},2026-03-01T09:01:00.000+0000\n" <>
        "#{deleted},Gone,true,,2026-03-01T09:02:00.000+0000\n"
    )

    File.write!(
      Path.join(dir, "manifest.json"),
      Jason.encode!(%{
        "runs" => [
          %{"file" => "run-merged.csv", "rows" => 3, "fetched_at" => "2026-03-02T02:00:00Z"}
        ]
      })
    )

    FixtureCorpus.Auth.advance()
    source = Info.source(Host.MergedCorpus, :salesforce)

    assert {:ok, %{landed: 3}} =
             Sync.run(
               source: source,
               stream: Info.stream_of(source, :merged_corpus),
               source_record: AshDiscreteBusinessEvents.Fixtures.SourceRecord,
               cursor: nil,
               fetched_at: ~U[2026-03-02 02:00:00.000000Z],
               transport: FixtureCorpus.Transport,
               auth_provider: FixtureCorpus.Auth
             )

    assert [live] = Observations.history(survivor, :merged_corpus)

    assert live.source_metadata |> Map.keys() |> Enum.filter(&(&1 in ["deleted", "merged_into"])) ==
             []

    assert [gone] = Observations.history(merged, :merged_corpus)
    assert gone.source_metadata["deleted"] == true
    assert gone.source_metadata["merged_into"] == survivor

    assert [plain] = Observations.history(deleted, :merged_corpus)
    assert plain.source_metadata["deleted"] == true
    refute Map.has_key?(plain.source_metadata, "merged_into")
  end

  test "a malformed corpus run is refused, naming the file", %{dir: dir} do
    File.write!(Path.join(dir, "run-broken.csv"), ~s(Id,Name\n001,"Acme\n))

    assert_raise RuntimeError, ~r/run-broken\.csv is not valid CSV/, fn ->
      FixtureCorpus.read_run("run-broken.csv")
    end
  end
end
