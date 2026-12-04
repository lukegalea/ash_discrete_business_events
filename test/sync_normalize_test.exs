# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SyncNormalizeTest do
  @moduledoc """
  A stream's `normalize {M, f, a}` rewrites each row before it lands
  (canonical datetime formats, say). A row it cannot normalise is
  refused and reported, never landed half-normalised; a normaliser that
  raises fails the run before its batch lands anything.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport
  alias AshDiscreteBusinessEvents.Adapters.Sync
  alias AshDiscreteBusinessEvents.Fixtures.Observations
  alias AshDiscreteBusinessEvents.Fixtures.SourceRecord
  alias AshDiscreteBusinessEvents.Info

  @moduletag :db

  defmodule Canonical do
    @moduledoc false

    # Synthetic: rewrites `CloseDate` (`MM/DD/YYYY`) as ISO 8601.
    def dates(%{"CloseDate" => "BOOM"}, _fields), do: raise("normaliser bug")
    def dates(%{"CloseDate" => "ZZ"}, _fields), do: :not_a_result

    def dates(row, fields) do
      Enum.reduce_while(fields, {:ok, row}, fn field, {:ok, acc} ->
        case iso_date(Map.get(acc, field)) do
          :absent -> {:cont, {:ok, acc}}
          {:ok, date} -> {:cont, {:ok, Map.put(acc, field, date)}}
          :error -> {:halt, {:error, {:unparseable_date, field}}}
        end
      end)
    end

    defp iso_date(nil), do: :absent

    defp iso_date(value) do
      case Regex.run(~r/\A(\d{2})\/(\d{2})\/(\d{4})\z/, value) do
        [_, m, d, y] -> {:ok, "#{y}-#{m}-#{d}"}
        nil -> :error
      end
    end
  end

  defmodule Host.Normalize do
    @moduledoc false
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :salesforce do
        adapter(AshDiscreteBusinessEvents.Adapters.SalesforceBulk20)
        auth(:nango, provider: "salesforce")
        cursor(:system_modstamp)
        region(:us)

        stream :normalized_opportunity do
          select "SELECT Id, CloseDate, SystemModstamp FROM Opportunity"

          normalize(
            {AshDiscreteBusinessEvents.SyncNormalizeTest.Canonical, :dates, [["CloseDate"]]}
          )
        end

        stream :raw_opportunity do
          select "SELECT Id, CloseDate, SystemModstamp FROM Opportunity"
        end
      end
    end
  end

  defmodule Auth do
    @moduledoc false
    def resolve(_source), do: {:ok, %{instance_url: "https://example.invalid", token: "t"}}
  end

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(AshDiscreteBusinessEvents.Test.Repo)
    :ok
  end

  defp sync(stream_name) do
    source = Info.source(Host.Normalize, :salesforce)

    Sync.run(
      source: source,
      stream: Info.stream_of(source, stream_name),
      source_record: SourceRecord,
      cursor: nil,
      fetched_at: ~U[2026-03-02 08:00:00.000000Z],
      transport: StrictTransport,
      auth_provider: Auth
    )
  end

  defp id_prefix do
    "006" <> String.pad_leading(Integer.to_string(System.unique_integer([:positive])), 9, "0")
  end

  defp row(prefix, n, close_date) do
    %{
      "Id" => prefix <> String.pad_leading(Integer.to_string(n), 3, "0"),
      "CloseDate" => close_date,
      "SystemModstamp" => "2026-03-01T09:0#{n}:00.000Z"
    }
  end

  test "the declaration reads back" do
    assert Info.stream(Host.Normalize, :salesforce, :normalized_opportunity).normalize ==
             {Canonical, :dates, [["CloseDate"]]}

    assert Info.stream(Host.Normalize, :salesforce, :raw_opportunity).normalize == nil
  end

  test "rows land normalised; a row that cannot be normalised is refused and reported" do
    prefix = id_prefix()

    StrictTransport.stage([
      row(prefix, 0, "03/31/2026"),
      row(prefix, 1, "31.03.2026"),
      row(prefix, 2, "ZZ"),
      row(prefix, 3, "")
    ])

    assert {:ok, summary} = sync(:normalized_opportunity)
    assert summary.landed == 1

    assert summary.refused == [
             %{
               external_id: prefix <> "001",
               reason: {:normalize_error, {:unparseable_date, "CloseDate"}}
             },
             %{external_id: prefix <> "002", reason: {:invalid_normalize_return, :not_a_result}},
             %{
               external_id: prefix <> "003",
               reason: {:normalize_error, {:unparseable_date, "CloseDate"}}
             }
           ]

    assert [version] = Observations.history(prefix <> "000", :normalized_opportunity)
    assert version.raw_payload["CloseDate"] == "2026-03-31"

    for n <- ["001", "002", "003"] do
      assert Observations.history(prefix <> n, :normalized_opportunity) == []
    end

    # Refused rows are reported, and the cursor still moves past them: the
    # last refused row's stamp (09:03) less the 300 s lookback.
    assert summary.cursor == %{"SystemModstamp" => "2026-03-01T08:58:00.000Z"}
  end

  test "a normaliser that raises fails the run before its batch lands anything" do
    prefix = id_prefix()
    StrictTransport.stage([row(prefix, 0, "03/31/2026"), row(prefix, 1, "BOOM")])

    assert {:error, %RuntimeError{message: "normaliser bug"}} = sync(:normalized_opportunity)
    assert Observations.history(prefix <> "000", :normalized_opportunity) == []
  end

  test "without normalize the row lands as fetched" do
    prefix = id_prefix()
    StrictTransport.stage([row(prefix, 0, "03/31/2026")])

    assert {:ok, %{landed: 1, refused: []}} = sync(:raw_opportunity)
    assert [version] = Observations.history(prefix <> "000", :raw_opportunity)
    assert version.raw_payload["CloseDate"] == "03/31/2026"
  end
end
