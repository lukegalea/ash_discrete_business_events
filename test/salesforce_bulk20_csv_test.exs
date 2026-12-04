# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.SalesforceBulk20CSVTest do
  @moduledoc """
  The Bulk 2.0 result parser honours RFC 4180 quoting: a quoted field may
  hold the delimiter, doubled quotes and line breaks, and none of them
  shifts a later column — whole, or fed in chunks split anywhere.
  """

  use ExUnit.Case, async: true

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV

  # Every quoting case at once, one record per case, CRLF and LF mixed.
  @tricky ~s("Id","Name","Note","SystemModstamp"\r\n) <>
            ~s("001A","Acme, Inc.","comma","2026-03-01T09:00:00.000Z"\r\n) <>
            ~s("001B","Line one\r\nline two","crlf inside","2026-03-01T09:01:00.000Z"\n) <>
            ~s("001C","Line one\nline two","lf inside","2026-03-01T09:02:00.000Z"\n) <>
            ~s("001D","The ""North"" site","doubled","2026-03-01T09:03:00.000Z"\n) <>
            ~s("001E","","empty quoted","2026-03-01T09:04:00.000Z"\n) <>
            ~s("001F","""","one quote","2026-03-01T09:05:00.000Z"\n) <>
            ~s("001G","""""","a quote pair","2026-03-01T09:06:00.000Z"\n) <>
            ~s(001H,plain,,2026-03-01T09:07:00.000Z\n)

  @expected [
    {"001A", "Acme, Inc.", "comma"},
    {"001B", "Line one\r\nline two", "crlf inside"},
    {"001C", "Line one\nline two", "lf inside"},
    {"001D", ~s(The "North" site), "doubled"},
    {"001E", "", "empty quoted"},
    {"001F", ~s("), "one quote"},
    {"001G", ~s(""), "a quote pair"},
    {"001H", "plain", ""}
  ]

  defp shape(rows), do: Enum.map(rows, &{&1["Id"], &1["Name"], &1["Note"]})

  describe "quoted fields" do
    test "commas, line breaks (CRLF and LF), doubled quotes, empty and quote-only fields" do
      assert {:ok, rows} = CSV.parse(@tricky)
      assert shape(rows) == @expected

      # No column shifted: every row still has its own stamp.
      assert Enum.map(rows, & &1["SystemModstamp"]) ==
               Enum.map(0..7, &"2026-03-01T09:0#{&1}:00.000Z")
    end

    test "an empty quoted field and an empty unquoted field are both the empty string" do
      assert {:ok, [%{"A" => "", "B" => "", "C" => "x"}]} = CSV.parse(~s(A,B,C\n"",,x\n))
    end

    test "a trailing empty field, with and without a final line break" do
      assert {:ok, [%{"A" => "1", "B" => ""}]} = CSV.parse("A,B\n1,\n")
      assert {:ok, [%{"A" => "1", "B" => ""}]} = CSV.parse("A,B\n1,")
      assert {:ok, [%{"A" => "1", "B" => "2"}]} = CSV.parse(~s(A,B\r\n1,"2"))
    end

    test "a header alone, or nothing, is no rows; blank lines between records are skipped" do
      assert {:ok, []} = CSV.parse("")
      assert {:ok, []} = CSV.parse("Id,Name\r\n")
      assert {:ok, [%{"Id" => "1"}, %{"Id" => "2"}]} = CSV.parse("Id\n1\n\n\r\n2\n")
    end
  end

  describe "chunk boundaries" do
    test "every split point of the result gives the same rows" do
      for at <- 0..byte_size(@tricky) do
        <<left::binary-size(^at), right::binary>> = @tricky
        assert {:ok, rows} = CSV.parse_chunks([left, right]), "split at byte #{at}"
        assert shape(rows) == @expected, "split at byte #{at}"
      end
    end

    test "one byte at a time gives the same rows" do
      chunks = for <<byte <- @tricky>>, do: <<byte>>
      assert {:ok, rows} = CSV.parse_chunks(chunks)
      assert shape(rows) == @expected
    end

    test "a split inside a quoted field's line break, and between a doubled quote's halves" do
      csv = ~s(Id,Name\n1,"a\r\nb ""c"" d"\n)
      {crlf, 2} = :binary.match(csv, "\r\n")
      {doubled, 2} = :binary.match(csv, ~s(""))

      for at <- [crlf + 1, doubled + 1] do
        <<left::binary-size(^at), right::binary>> = csv
        assert {:ok, [%{"Name" => ~s(a\r\nb "c" d)}]} = CSV.parse_chunks([left, right])
      end
    end

    test "the incremental API: new, feed, finish" do
      state = CSV.new()
      assert {:ok, state} = CSV.feed(state, ~s(Id,Name\n1,"Acme,))
      assert {:ok, state} = CSV.feed(state, ~s( Inc."\n))
      assert {:ok, [%{"Id" => "1", "Name" => "Acme, Inc."}]} = CSV.finish(state)
    end
  end

  describe "malformed input is an error, never a guess" do
    test "a quoted field still open at the end" do
      assert {:error, {:unterminated_quoted_field, record: 2}} = CSV.parse(~s(Id,Name\n1,"Acme\n))
    end

    test "a quote inside an unquoted field" do
      assert {:error, {:unexpected_quote, record: 2}} = CSV.parse(~s(Id,Name\n1,Ac"me\n))
    end

    test "a character after a closing quote" do
      assert {:error, {:unexpected_character_after_quote, record: 3}} =
               CSV.parse(~s(Id,Name\n1,"a"\n2,"b"c\n))
    end

    test "a record whose field count differs from the header's" do
      assert {:error, {:field_count_mismatch, record: 2, expected: 2, got: 3}} =
               CSV.parse("Id,Name\n1,Acme,extra\n")

      assert {:error, {:field_count_mismatch, record: 3, expected: 2, got: 1}} =
               CSV.parse("Id,Name\n1,Acme\n2\n")
    end
  end
end
