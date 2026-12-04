# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV do
  @moduledoc """
  The Bulk 2.0 result-set parser: RFC 4180 CSV into row maps keyed by
  the header's field names, every value the string the source sent.

  Quoting is honoured in full: a quoted field may hold the delimiter, a
  doubled quote (`""` is one `"`) and line breaks (CRLF or LF), and an
  empty quoted field is an empty string. Records end at CRLF or LF
  outside quotes. Blank lines between records are skipped.

  The parser is incremental: `new/0`, `feed/2` per chunk, `finish/1` at
  the end. A chunk boundary may fall anywhere, inside a quoted field,
  between a doubled quote's two halves, or between a CR and its LF, and
  the rows are the same as for the whole text. `parse/1` and
  `parse_chunks/1` wrap the three.

  Malformed input is an error, never a guess: a quote inside an unquoted
  field, a character after a closing quote, a quoted field still open at
  the end, and a record whose field count differs from the header's.
  Errors name the record's position (the header is record 1) and never
  carry field content.
  """

  defstruct mode: :row_start, field: "", row: [], rows: [], header: nil, record: 1

  @opaque t :: %__MODULE__{}

  @typedoc "Why a result set could not be parsed."
  @type error ::
          {:unexpected_quote, record: pos_integer()}
          | {:unexpected_character_after_quote, record: pos_integer()}
          | {:unterminated_quoted_field, record: pos_integer()}
          | {:field_count_mismatch,
             record: pos_integer(), expected: non_neg_integer(), got: non_neg_integer()}

  # Outside quotes these end a run of plain bytes.
  @specials [",", "\r", "\n", "\""]

  @doc "Parses a whole result set."
  @spec parse(binary()) :: {:ok, [%{String.t() => String.t()}]} | {:error, error()}
  def parse(csv) when is_binary(csv), do: parse_chunks([csv])

  @doc "Parses a result set delivered as an enumerable of binary chunks."
  @spec parse_chunks(Enumerable.t()) :: {:ok, [%{String.t() => String.t()}]} | {:error, error()}
  def parse_chunks(chunks) do
    chunks
    |> Enum.reduce_while({:ok, new()}, fn chunk, {:ok, state} ->
      case feed(state, chunk) do
        {:ok, _state} = ok -> {:cont, ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, state} -> finish(state)
      {:error, _reason} = error -> error
    end
  end

  @doc "A parser at the start of a result set."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Feeds the next chunk of the result set."
  @spec feed(t(), binary()) :: {:ok, t()} | {:error, error()}
  def feed(%__MODULE__{} = state, chunk) when is_binary(chunk), do: scan(chunk, state)

  @doc "Ends the result set: the rows, in order."
  @spec finish(t()) :: {:ok, [%{String.t() => String.t()}]} | {:error, error()}
  def finish(%__MODULE__{mode: :quoted} = state),
    do: {:error, {:unterminated_quoted_field, record: state.record}}

  def finish(%__MODULE__{mode: mode} = state) when mode in [:row_start, :cr],
    do: {:ok, Enum.reverse(state.rows)}

  def finish(%__MODULE__{} = state) do
    with {:ok, state} <- state |> push_field() |> end_row() do
      {:ok, Enum.reverse(state.rows)}
    end
  end

  defp scan(<<>>, state), do: {:ok, state}

  # A CR outside quotes has already ended its record; the LF after it is
  # the same line break (it may arrive in the next chunk).
  defp scan(<<?\n, rest::binary>>, %{mode: :cr} = state),
    do: scan(rest, %{state | mode: :row_start})

  defp scan(rest, %{mode: :cr} = state), do: scan(rest, %{state | mode: :row_start})

  # A blank line between records.
  defp scan(<<c, rest::binary>>, %{mode: :row_start} = state) when c in [?\r, ?\n],
    do: scan(rest, %{state | mode: line_break_mode(c)})

  defp scan(<<?", rest::binary>>, %{mode: mode} = state) when mode in [:row_start, :field_start],
    do: scan(rest, %{state | mode: :quoted})

  defp scan(<<?", rest::binary>>, %{mode: :quote_seen} = state),
    do: scan(rest, %{state | mode: :quoted, field: state.field <> "\""})

  defp scan(<<?", _rest::binary>>, %{mode: :unquoted} = state),
    do: {:error, {:unexpected_quote, record: state.record}}

  defp scan(<<?", rest::binary>>, %{mode: :quoted} = state),
    do: scan(rest, %{state | mode: :quote_seen})

  defp scan(<<?,, rest::binary>>, %{mode: mode} = state) when mode != :quoted,
    do: scan(rest, %{push_field(state) | mode: :field_start})

  defp scan(<<c, rest::binary>>, %{mode: mode} = state)
       when c in [?\r, ?\n] and mode != :quoted do
    with {:ok, state} <- state |> push_field() |> end_row() do
      scan(rest, %{state | mode: line_break_mode(c)})
    end
  end

  defp scan(_bin, %{mode: :quote_seen} = state),
    do: {:error, {:unexpected_character_after_quote, record: state.record}}

  defp scan(bin, %{mode: :quoted} = state) do
    {plain, rest} = take_until(bin, "\"")
    scan(rest, %{state | field: state.field <> plain})
  end

  defp scan(bin, state) do
    {plain, rest} = take_until(bin, @specials)
    scan(rest, %{state | mode: :unquoted, field: state.field <> plain})
  end

  defp line_break_mode(?\r), do: :cr
  defp line_break_mode(?\n), do: :row_start

  defp take_until(bin, pattern) do
    case :binary.match(bin, pattern) do
      {pos, _len} -> {binary_part(bin, 0, pos), binary_part(bin, pos, byte_size(bin) - pos)}
      :nomatch -> {bin, <<>>}
    end
  end

  defp push_field(state), do: %{state | row: [state.field | state.row], field: ""}

  defp end_row(%{header: nil} = state) do
    {:ok, %{state | header: Enum.reverse(state.row), row: [], record: state.record + 1}}
  end

  defp end_row(%{header: header, row: row} = state) do
    expected = length(header)

    case length(row) do
      ^expected ->
        record = header |> Enum.zip(Enum.reverse(row)) |> Map.new()
        {:ok, %{state | rows: [record | state.rows], row: [], record: state.record + 1}}

      got ->
        {:error, {:field_count_mismatch, record: state.record, expected: expected, got: got}}
    end
  end
end
