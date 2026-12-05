# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport do
  @moduledoc """
  A strict Bulk 2.0 fixture transport for tests: it answers the SOQL the
  adapter writes the way an org would, against rows the test staged.
  Hosts and connector packages test their streams against it instead of
  writing their own double: no SOQL parser and no Elixir twin of a
  stream's window in the host's tests.

      alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.StrictTransport

      StrictTransport.stage(
        %{
          "Account" => [
            %{"Id" => "001A", "Name" => "Acme", "StageName" => "Closed Won",
              "SystemModstamp" => "2026-03-01T09:00:00.000Z"}
          ],
          "Contact" => [
            %{"Id" => "003A", "LastName" => "Doe",
              "SystemModstamp" => "2026-03-01T09:05:00.000Z"}
          ]
        },
        today: ~D[2026-03-02],
        strict_fields: true
      )

      {:ok, summary} =
        AshDiscreteBusinessEvents.Adapters.Sync.run(
          source: source,
          stream: stream,
          source_record: MyApp.SourceRecord,
          cursor: nil,
          transport: StrictTransport,
          auth_provider: MyApp.TestAuth
        )

  It is a test helper: state lives in the CALLING process's dictionary
  (a sync runs in the caller's process), so concurrent tests never see
  each other's rows. `stage/2` before syncing.

  ## What it honours

    * **Rows per object.** `stage/2` takes a map of sObject name to rows.
      A query is answered from the rows staged under its `FROM` object
      only. A query against an object nothing was staged under is refused
      as Salesforce refuses an unknown sObject on job create:
      `{:error, {:job_create_failed, 400, [%{"errorCode" => "INVALID_TYPE",
      "message" => "...sObject type 'X' is not supported..."}]}}`. Object
      names match exactly (Salesforce ignores case; this transport does
      not).
    * **The query's shape.** `SELECT <fields> FROM <object> [WHERE
      (<condition>) AND …] ORDER BY SystemModstamp, Id [LIMIT n]`, the
      shape the adapter writes. Anything else is refused with
      `{:error, {:malformed_query, detail}}`.
    * **The cursor.** `SystemModstamp > T` and the keyset form
      `SystemModstamp > T OR (SystemModstamp = T AND Id > 'id')`. Datetime
      literals must be unquoted ISO 8601 (SOQL refuses a quoted datetime,
      and so does this transport).
    * **`WHERE`.** A tokenizer that respects quotes feeds a recursive-descent
      parser. The grammar is:

          expression := term ((AND term)* | (OR term)*)
          term       := NOT term | ( expression ) | comparison
          comparison := Field <op> literal

      `AND`, `OR` and `NOT` are case-insensitive. `NOT` binds tighter than
      `AND`. As in SOQL, `AND` and `OR` may not be mixed at one level:
      `a = 1 AND b = 2 OR c = 3` is refused with `{:error,
      {:malformed_query, "unexpected token: 'OR'" <> _}}`; write
      `(a = 1 AND b = 2) OR c = 3`. Parentheses nest to any depth.

      A comparison's operator is `=`, `!=`, `<`, `<=`, `>` or `>=`; its
      literal is one of

        * a quoted string (`'O\\'Brien'`; compared exactly, so
          case-sensitive, unlike SOQL), `true` or `false` (`=`, `!=`);
        * `null` (`=`, `!=`): a field is null when the row lacks it, holds
          `nil` or holds `""`; `Field != 'x'` is true for a null field;
          ordering comparisons against a null field are false;
        * a number (`-?123`, `1.5`; compared numerically);
        * an unquoted datetime (`2026-03-01T09:00:00.000Z`, also
          `+0000`/`+00:00` offsets), compared as an instant; a quoted
          datetime or date is refused, as SOQL refuses it;
        * an unquoted date (`2026-03-01`), compared with the date part of
          the row's value;
        * `LAST_N_DAYS:n` (`=` only): true when the row's value falls from
          the start of the day `n` days before `today` through the end of
          `today`, UTC. A datetime value is converted to UTC and its date
          taken; a `YYYY-MM-DD` value is a date. `today` is the `Date`
          staged with the `:today` option; a `LAST_N_DAYS` condition with
          no `:today` staged is refused with `{:malformed_query, _}`, and
          the wall clock is never read.

      A parenthesised group whose exact text was registered with the
      `:conditions` option is answered by that predicate (at any depth, or
      for the whole `WHERE`). Any other condition (`LIKE`, `IN`, a
      relationship field, a function) is refused with `{:malformed_query,
      "unknown condition: ..."}`, never ignored.
    * **Strict fields** (`strict_fields: true`). A field the query names,
      selected, in the `WHERE` or in the `ORDER BY`, that the object's
      staged rows do not have is refused as Salesforce refuses an unknown
      column on job create: `{:error, {:job_create_failed, 400,
      [%{"errorCode" => "INVALID_FIELD", "message" => "...No such column
      'Foo' on entity 'Account'..."}]}}`. The fields an object has are the
      keys present in any of its staged rows plus those declared with
      `fields:`; field names match exactly. An object staged with no rows
      has no keys to check, so `stage/2` raises unless `fields:` declares
      them. Without `strict_fields`, a selected field a row lacks is empty
      and a `WHERE` on it sees null.
    * **`query` versus `queryAll`.** The adapter passes the job operation
      as the `:operation` option. A plain `query` does not return rows
      whose `IsDeleted` or `IsArchived` is `"true"`; `queryAll` does.
    * **Merged rows.** Salesforce deletes the losing record of a merge and
      names the survivor in `MasterRecordId`: stage such a row as
      `%{"IsDeleted" => "true", "MasterRecordId" => "<survivor id>"}` (a
      live row has `"MasterRecordId"` empty or absent). Like any deleted
      row it is hidden from a plain `query`, returned by `queryAll`, and
      served with `MasterRecordId` when the stream's `select` names it.
    * **Order, `LIMIT` and field projection.** Rows are filtered, ordered
      by `SystemModstamp, Id`, cut at the `LIMIT` and projected onto the
      selected fields (a field a row lacks is empty, as Salesforce writes
      a null).
    * **Result CSV and paging.** Results are written as Bulk 2.0 writes
      them, a header and every field quoted, split into pages of
      `:page_size` rows (a job with more than one page reports
      `pk_chunked?: true`), and each page is read back in
      `:chunk_bytes`-sized chunks through the package's CSV parser.
    * **Job state.** `:polls_before_complete` polls answer `:in_progress`
      before the job completes (`:never` keeps it in progress forever).

  Every download sends `{:strict_bulk20, soql, served_ids}` to the
  calling process, so a test can assert what each batch served.

  A staged row's `SystemModstamp` must be an ISO 8601 datetime and its
  values for fields a condition compares must parse as that literal's type
  (a number, a datetime, a date); a row that does not raises
  `ArgumentError`, because the test staged an impossible row.
  """

  @behaviour AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.Transport

  alias AshDiscreteBusinessEvents.Adapters.SalesforceBulk20.CSV

  @query ~r/\ASELECT (?<fields>[A-Za-z0-9_]+(?:, [A-Za-z0-9_]+)*) FROM (?<object>[A-Za-z0-9_]+)(?: WHERE (?<where>.+?))? ORDER BY SystemModstamp, Id(?: LIMIT (?<limit>[1-9][0-9]*))?\z/s
  @datetime ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?(Z|[+-]\d{2}:?\d{2})\z/
  @date ~r/\A\d{4}-\d{2}-\d{2}\z/
  @number ~r/\A-?\d+(?:\.\d+)?\z/
  @last_n_days ~r/\ALAST_N_DAYS:(\d+)\z/i
  @identifier ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @string ~r/\A'(?:[^'\\]|\\.)*'/s
  @operator ~r/\A(?:!=|<=|>=|=|<|>)/
  @word ~r/\A(?:[^\s()'=<>!]|!(?!=))+/
  @operators %{"=" => :eq, "!=" => :ne, "<" => :lt, "<=" => :le, ">" => :gt, ">=" => :ge}
  @hidden_flags ["IsDeleted", "IsArchived"]

  @typedoc "A staged row: field name to the string value the API would send."
  @type row :: %{optional(String.t()) => String.t()}

  @doc """
  Stages rows for the calling process (replacing anything staged before):
  `%{"<sObject name>" => [row]}`. Each query is answered from the rows
  under its `FROM` object; an object not in the map is refused as an
  unknown sObject.

  Options:

    * `:today` — a `Date`, the day `LAST_N_DAYS:n` counts back from. A
      `LAST_N_DAYS` condition is refused when none is staged.
    * `:strict_fields` — `true` refuses a query naming a field the
      object's rows do not have (see the moduledoc). Default `false`.
    * `:fields` — `%{"<sObject name>" => ["Field", …]}`, fields to treat
      as present under `strict_fields` even if no staged row has them
      (required for an object staged with no rows).
    * `:conditions` — `%{"<static where>" => (row -> boolean)}`, the
      conditions the transport accepts besides the ones it evaluates
      itself. Matched by the exact text of a parenthesised group.
    * `:page_size` — rows per result page (default: one page).
    * `:chunk_bytes` — the size of the chunks each page is parsed in
      (default 7: small, so chunk boundaries fall inside fields).
    * `:line_ending` — `"\\n"` (default) or `"\\r\\n"`.
    * `:polls_before_complete` — how many polls of each job answer
      `:in_progress` first (default 0); `:never` never completes.
  """
  @spec stage(%{optional(String.t()) => [row()]}, keyword()) :: :ok
  def stage(rows_by_object, opts \\ []) when is_map(rows_by_object) do
    validate_rows!(rows_by_object)
    declared = declared_fields!(rows_by_object, Keyword.get(opts, :fields, %{}))

    Process.put(__MODULE__, %{
      rows: rows_by_object,
      known_fields:
        if(Keyword.get(opts, :strict_fields, false),
          do: known_fields!(rows_by_object, declared)
        ),
      today: today!(Keyword.get(opts, :today)),
      conditions: Keyword.get(opts, :conditions, %{}),
      page_size: Keyword.get(opts, :page_size),
      chunk_bytes: Keyword.get(opts, :chunk_bytes, 7),
      line_ending: Keyword.get(opts, :line_ending, "\n"),
      polls_before_complete: Keyword.get(opts, :polls_before_complete, 0)
    })

    :ok
  end

  defp validate_rows!(rows_by_object) do
    for {object, rows} <- rows_by_object, not (is_binary(object) and is_list(rows)) do
      raise ArgumentError,
            "#{inspect(__MODULE__)}.stage/2 takes %{\"<sObject>\" => [row]}; " <>
              "got #{inspect(object)} => #{inspect(rows)}"
    end

    :ok
  end

  defp declared_fields!(rows_by_object, declared) do
    case Map.keys(declared) -- Map.keys(rows_by_object) do
      [] ->
        declared

      unstaged ->
        raise ArgumentError,
              "#{inspect(__MODULE__)}.stage/2: `fields:` names objects nothing is staged " <>
                "under: #{inspect(unstaged)}"
    end
  end

  defp known_fields!(rows_by_object, declared) do
    Map.new(rows_by_object, fn {object, rows} ->
      known =
        rows
        |> Enum.flat_map(&Map.keys/1)
        |> Enum.concat(Map.get(declared, object, []))
        |> MapSet.new()

      if MapSet.size(known) == 0 do
        raise ArgumentError,
              "#{inspect(__MODULE__)}.stage/2: strict_fields has no rows to read the fields of " <>
                "#{object} from; declare them with `fields: %{#{inspect(object)} => [...]}`"
      end

      {object, known}
    end)
  end

  defp today!(nil), do: nil
  defp today!(%Date{} = today), do: today

  defp today!(other),
    do: raise(ArgumentError, "stage/2 `today:` must be a Date, got #{inspect(other)}")

  @doc "Writes `rows` as Bulk 2.0 result CSV: a header, every field quoted."
  @spec encode([row()], [String.t()], String.t()) :: String.t()
  def encode(rows, fields, line_ending \\ "\n") do
    lines = [fields | Enum.map(rows, fn row -> Enum.map(fields, &field_value(row, &1)) end)]

    Enum.map_join(lines, "", fn values ->
      Enum.map_join(values, ",", &("\"" <> String.replace(&1, "\"", "\"\"") <> "\"")) <>
        line_ending
    end)
  end

  defp field_value(row, field) do
    case Map.get(row, field) do
      nil -> ""
      value -> to_string(value)
    end
  end

  @impl true
  def create_query_job(_conn, soql, opts) do
    config = config!()
    operation = Keyword.get(opts, :operation, :query)

    with {:ok, query} <- parse(soql, config),
         {:ok, staged} <- object_rows(config, query, soql),
         :ok <- check_fields(config, query, soql) do
      rows =
        staged
        |> Enum.filter(&(visible?(&1, operation) and query.where.(&1)))
        |> Enum.sort_by(&{DateTime.to_unix(stamp!(&1["SystemModstamp"]), :microsecond), &1["Id"]})
        |> take(query.limit)

      pages =
        rows
        |> paginate(config.page_size)
        |> Enum.map(&encode(&1, query.fields, config.line_ending))

      job_id = "750" <> Integer.to_string(System.unique_integer([:positive]))

      Process.put({__MODULE__, job_id}, %{
        soql: soql,
        pages: pages,
        polls_left: config.polls_before_complete
      })

      {:ok, job_id}
    end
  end

  @impl true
  def job_state(_conn, job_id, _opts) do
    case Process.get({__MODULE__, job_id}) do
      nil ->
        {:error, {:unknown_job, job_id}}

      %{polls_left: :never} ->
        {:ok, :in_progress}

      %{polls_left: 0} ->
        {:ok, :completed}

      %{polls_left: n} = job ->
        Process.put({__MODULE__, job_id}, %{job | polls_left: n - 1})
        {:ok, :in_progress}
    end
  end

  @impl true
  def download_results(_conn, job_id, _opts) do
    %{soql: soql, pages: pages} = Process.get({__MODULE__, job_id})
    %{chunk_bytes: size} = config!()

    pages
    |> Enum.reduce_while({:ok, []}, fn page, {:ok, acc} ->
      case page |> chunks(size) |> CSV.parse_chunks() do
        {:ok, rows} -> {:cont, {:ok, acc ++ rows}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} ->
        send(self(), {:strict_bulk20, soql, Enum.map(rows, & &1["Id"])})
        {:ok, %{records: rows, pk_chunked?: length(pages) > 1}}

      error ->
        error
    end
  end

  defp config! do
    Process.get(__MODULE__) || raise "#{inspect(__MODULE__)}: stage/2 the rows first"
  end

  # A plain query hides what the source reports as deleted or archived.
  defp visible?(_row, :query_all), do: true
  defp visible?(row, _query), do: not Enum.any?(@hidden_flags, &(Map.get(row, &1) == "true"))

  defp paginate([], _size), do: [[]]
  defp paginate(rows, nil), do: [rows]
  defp paginate(rows, size) when is_integer(size) and size > 0, do: Enum.chunk_every(rows, size)

  defp chunks(<<>>, _size), do: []
  defp chunks(bin, size) when byte_size(bin) <= size, do: [bin]

  defp chunks(bin, size) do
    <<chunk::binary-size(^size), rest::binary>> = bin
    [chunk | chunks(rest, size)]
  end

  defp take(rows, nil), do: rows
  defp take(rows, limit), do: Enum.take(rows, limit)

  # ── what the org refuses on job create ────────────────────────────────

  defp object_rows(config, query, soql) do
    case Map.fetch(config.rows, query.object) do
      {:ok, rows} ->
        {:ok, rows}

      :error ->
        {at, _} = :binary.match(soql, " FROM " <> query.object)

        refusal(
          "INVALID_TYPE",
          soql,
          at + 6,
          "sObject type '#{query.object}' is not supported. If you are attempting to use a " <>
            "custom object, be sure to append the '__c' after the entity name. Please " <>
            "reference your WSDL or the describe call for the appropriate names."
        )
    end
  end

  defp check_fields(%{known_fields: nil}, _query, _soql), do: :ok

  defp check_fields(%{known_fields: known}, query, soql) do
    known = Map.fetch!(known, query.object)
    named = query.fields ++ query.where_fields ++ ["SystemModstamp", "Id"]

    case Enum.find(named, &(not MapSet.member?(known, &1))) do
      nil ->
        :ok

      field ->
        [{at, _}] = Regex.run(~r/\b#{Regex.escape(field)}\b/, soql, return: :index)

        refusal(
          "INVALID_FIELD",
          soql,
          at,
          "No such column '#{field}' on entity '#{query.object}'. If you are attempting to " <>
            "use a custom field, be sure to append the '__c' after the custom field name. " <>
            "Please reference your WSDL or the describe call for the appropriate names."
        )
    end
  end

  # The shape `ReqTransport.create_query_job/3` returns for a non-2xx:
  # the status and the decoded JSON error list, the offending SOQL quoted
  # with a caret under the token.
  defp refusal(code, soql, at, detail) do
    message =
      "\n#{soql}\n#{String.duplicate(" ", at)}^\nERROR at Row:1:Column:#{at + 1}\n#{detail}"

    {:error, {:job_create_failed, 400, [%{"errorCode" => code, "message" => message}]}}
  end

  # ── the query ─────────────────────────────────────────────────────────

  defp parse(soql, config) do
    with %{"fields" => fields, "object" => object, "where" => where, "limit" => limit} <-
           Regex.named_captures(@query, soql) || {:error, {:malformed_query, soql}},
         {:ok, ast} <- parse_where(where, config) do
      {:ok,
       %{
         fields: String.split(fields, ", "),
         object: object,
         where: compile(ast),
         where_fields: where_fields(ast),
         limit: if(limit == "", do: nil, else: String.to_integer(limit))
       }}
    end
  end

  defp parse_where("", _config), do: {:ok, {:and, []}}

  defp parse_where(text, config) do
    ctx = %{text: text, config: config}

    case Map.fetch(config.conditions, text) do
      {:ok, predicate} ->
        {:ok, {:custom, predicate}}

      :error ->
        with {:ok, tokens} <- tokenize(text), do: parse_all(tokens, ctx)
    end
  end

  # ── tokenizer: parentheses, quoted strings, operators and words, each
  # with its byte span in the text ────────────────────────────────────────

  defp tokenize(text), do: lex(text, 0, [])

  defp lex(<<>>, _pos, acc), do: {:ok, Enum.reverse(acc)}

  defp lex(<<c, rest::binary>>, pos, acc) when c in [?\s, ?\t, ?\r, ?\n],
    do: lex(rest, pos + 1, acc)

  defp lex(<<?(, rest::binary>>, pos, acc),
    do: lex(rest, pos + 1, [{:lparen, "(", pos, pos + 1} | acc])

  defp lex(<<?), rest::binary>>, pos, acc),
    do: lex(rest, pos + 1, [{:rparen, ")", pos, pos + 1} | acc])

  defp lex(<<?', _::binary>> = text, pos, acc) do
    case Regex.run(@string, text) do
      [quoted] -> lex_token(text, pos, acc, :string, quoted, unescape(quoted))
      nil -> {:error, {:malformed_query, "unterminated string literal: " <> text}}
    end
  end

  defp lex(text, pos, acc) do
    case Regex.run(@operator, text) do
      [operator] ->
        lex_token(text, pos, acc, :op, operator, operator)

      nil ->
        [word] = Regex.run(@word, text)
        lex_token(text, pos, acc, :word, word, word)
    end
  end

  defp lex_token(text, pos, acc, kind, source, value) do
    size = byte_size(source)
    rest = binary_part(text, size, byte_size(text) - size)
    lex(rest, pos + size, [{kind, value, pos, pos + size} | acc])
  end

  defp unescape(quoted) do
    quoted
    |> binary_part(1, byte_size(quoted) - 2)
    |> String.replace(~r/\\(.)/s, "\\1")
  end

  # ── parser ────────────────────────────────────────────────────────────

  defp parse_all(tokens, ctx) do
    case expression(tokens, ctx) do
      {:ok, ast, []} -> {:ok, ast}
      {:ok, _ast, [{_, _, from, to} | _]} -> unexpected(ctx, from, to)
      {:error, _} = error -> error
    end
  end

  # term (AND term)* | term (OR term)*; mixing the two at one level is
  # refused, as SOQL refuses it.
  defp expression(tokens, ctx) do
    with {:ok, first, rest} <- term(tokens, ctx), do: chain([first], rest, nil, ctx)
  end

  defp chain(terms, [{:word, word, from, to} | rest] = tokens, connective, ctx) do
    case {String.upcase(word), connective} do
      {keyword, nil} when keyword in ["AND", "OR"] -> chain_term(terms, rest, keyword, ctx)
      {keyword, keyword} -> chain_term(terms, rest, keyword, ctx)
      {keyword, _other} when keyword in ["AND", "OR"] -> unexpected(ctx, from, to, true)
      _ -> {:ok, node(terms, connective), tokens}
    end
  end

  defp chain(terms, rest, connective, _ctx), do: {:ok, node(terms, connective), rest}

  defp chain_term(terms, tokens, connective, ctx) do
    with {:ok, next, rest} <- term(tokens, ctx), do: chain([next | terms], rest, connective, ctx)
  end

  defp node([only], nil), do: only
  defp node(terms, "AND"), do: {:and, Enum.reverse(terms)}
  defp node(terms, "OR"), do: {:or, Enum.reverse(terms)}

  defp term([{:word, word, _, _} | rest] = tokens, ctx) do
    if String.upcase(word) == "NOT" and not match?([{:op, _, _, _} | _], rest) do
      with {:ok, negated, rest} <- term(rest, ctx), do: {:ok, {:not, negated}, rest}
    else
      comparison(tokens, ctx)
    end
  end

  defp term([{:lparen, _, _, _} | rest], ctx) do
    with {:ok, inner, after_group} <- close_group(rest, 0, []),
         {:ok, ast} <- group(inner, ctx) do
      {:ok, ast, after_group}
    end
  end

  defp term([], _ctx), do: {:error, {:malformed_query, "unexpected end of condition"}}
  defp term(tokens, ctx), do: comparison(tokens, ctx)

  defp close_group([{:rparen, _, _, _} | rest], 0, acc), do: {:ok, Enum.reverse(acc), rest}

  defp close_group([{:rparen, _, _, _} = token | rest], depth, acc),
    do: close_group(rest, depth - 1, [token | acc])

  defp close_group([{:lparen, _, _, _} = token | rest], depth, acc),
    do: close_group(rest, depth + 1, [token | acc])

  defp close_group([token | rest], depth, acc), do: close_group(rest, depth, [token | acc])
  defp close_group([], _depth, _acc), do: {:error, {:malformed_query, "unbalanced parentheses"}}

  defp group([], _ctx), do: {:error, {:malformed_query, "empty parentheses"}}

  defp group([{_, _, from, _} | _] = inner, ctx) do
    {_, _, _, to} = List.last(inner)

    case Map.fetch(ctx.config.conditions, binary_part(ctx.text, from, to - from)) do
      {:ok, predicate} -> {:ok, {:custom, predicate}}
      :error -> parse_all(inner, ctx)
    end
  end

  defp comparison(
         [{:word, field, from, _}, {:op, op, _, _}, {kind, value, _, to} | rest],
         ctx
       )
       when kind in [:word, :string] do
    op = Map.fetch!(@operators, op)

    with true <- Regex.match?(@identifier, field),
         {:ok, literal} <- literal(kind, value, field, ctx.config),
         true <- allowed?(op, literal) do
      {:ok, {:cmp, field, op, literal}, rest}
    else
      {:error, _} = error -> error
      _ -> unknown(ctx, from, to)
    end
  end

  defp comparison([{_, _, from, _} | _] = tokens, ctx),
    do: unknown(ctx, from, condition_end(tokens, 0, from))

  # Where the unreadable condition stops: before the `AND`/`OR` or the
  # closing parenthesis that ends it.
  defp condition_end([{kind, value, _from, to} | rest], depth, last) do
    cond do
      depth == 0 and kind == :rparen -> last
      depth == 0 and kind == :word and String.upcase(value) in ["AND", "OR"] -> last
      true -> condition_end(rest, depth + paren_depth(kind), to)
    end
  end

  defp condition_end([], _depth, last), do: last

  defp paren_depth(:lparen), do: 1
  defp paren_depth(:rparen), do: -1
  defp paren_depth(_kind), do: 0

  defp allowed?(op, :null), do: op in [:eq, :ne]
  defp allowed?(op, {:bool, _}), do: op in [:eq, :ne]
  defp allowed?(op, {:last_n_days, _, _}), do: op == :eq
  defp allowed?(_op, _literal), do: true

  defp literal(:string, value, field, _config) do
    cond do
      Regex.match?(@datetime, value) -> quoted(field, "dateTime", value)
      Regex.match?(@date, value) -> quoted(field, "date", value)
      true -> {:ok, {:string, value}}
    end
  end

  defp literal(:word, word, _field, config) do
    upcased = String.upcase(word)

    cond do
      upcased in ["TRUE", "FALSE"] -> {:ok, {:bool, String.downcase(word)}}
      upcased == "NULL" -> {:ok, :null}
      captures = Regex.run(@last_n_days, word) -> last_n_days(captures, word, config)
      Regex.match?(@datetime, word) -> datetime_literal(word)
      Regex.match?(@date, word) -> date_literal(word)
      Regex.match?(@number, word) -> {:ok, {:number, parse_number!(word)}}
      true -> :unknown
    end
  end

  defp quoted(field, type, value) do
    {:error,
     {:malformed_query,
      "value of filter criterion for field '#{field}' must be of type #{type} and " <>
        "should not be enclosed in quotes: '#{value}'"}}
  end

  defp last_n_days([_, n], _word, %{today: %Date{} = today}),
    do: {:ok, {:last_n_days, String.to_integer(n), today}}

  defp last_n_days(_captures, word, _config) do
    {:error,
     {:malformed_query,
      "#{word} needs a `today:` staged with stage/2 (the transport never reads the clock)"}}
  end

  defp datetime_literal(word) do
    case parse_datetime(word) do
      {:ok, dt} -> {:ok, {:datetime, dt}}
      :error -> {:error, {:malformed_query, "not a datetime literal: " <> word}}
    end
  end

  defp date_literal(word) do
    case Date.from_iso8601(word) do
      {:ok, date} -> {:ok, {:date, date}}
      {:error, _} -> {:error, {:malformed_query, "not a date literal: " <> word}}
    end
  end

  defp unknown(ctx, from, to),
    do:
      {:error,
       {:malformed_query, "unknown condition: " <> binary_part(ctx.text, from, to - from)}}

  defp unexpected(ctx, from, to, mixed? \\ false) do
    token = binary_part(ctx.text, from, to - from)
    hint = if mixed?, do: "; parenthesise to mix AND and OR", else: ""
    {:error, {:malformed_query, "unexpected token: '#{token}'#{hint}"}}
  end

  # ── evaluation ────────────────────────────────────────────────────────

  defp compile({:and, nodes}) do
    tests = Enum.map(nodes, &compile/1)
    fn row -> Enum.all?(tests, & &1.(row)) end
  end

  defp compile({:or, nodes}) do
    tests = Enum.map(nodes, &compile/1)
    fn row -> Enum.any?(tests, & &1.(row)) end
  end

  defp compile({:not, node}) do
    test = compile(node)
    fn row -> not test.(row) end
  end

  defp compile({:custom, predicate}), do: predicate
  defp compile({:cmp, field, op, literal}), do: compare_field(field, op, literal)

  defp where_fields({:cmp, field, _op, _literal}), do: [field]
  defp where_fields({:not, node}), do: where_fields(node)
  defp where_fields({:custom, _predicate}), do: []
  defp where_fields({_connective, nodes}), do: Enum.flat_map(nodes, &where_fields/1)

  defp compare_field(field, :eq, :null), do: &(row_value(&1, field) == nil)
  defp compare_field(field, :ne, :null), do: &(row_value(&1, field) != nil)

  defp compare_field(field, :eq, {:last_n_days, n, today}) do
    first = Date.add(today, -n)

    fn row ->
      case row_value(row, field) do
        nil ->
          false

        value ->
          day = day!(value, field)
          Date.compare(day, first) != :lt and Date.compare(day, today) != :gt
      end
    end
  end

  defp compare_field(field, op, {kind, expected}) do
    fn row ->
      case row_value(row, field) do
        nil -> op == :ne
        value -> holds?(op, order(cast!(kind, value, field), expected))
      end
    end
  end

  # A staged row holds strings, as the API sends them; an absent or empty
  # field is SOQL's null.
  defp row_value(row, field) do
    case Map.get(row, field) do
      nil -> nil
      "" -> nil
      value -> to_string(value)
    end
  end

  defp cast!(kind, value, _field) when kind in [:string, :bool], do: value
  defp cast!(:datetime, value, field), do: datetime!(value, field)
  defp cast!(:date, value, field), do: day!(String.slice(value, 0, 10), field)
  defp cast!(:number, value, field), do: number!(value, field)

  defp order(%DateTime{} = a, b), do: DateTime.compare(a, b)
  defp order(%Date{} = a, b), do: Date.compare(a, b)
  defp order(a, b) when a < b, do: :lt
  defp order(a, b) when a == b, do: :eq
  defp order(_a, _b), do: :gt

  defp holds?(:eq, order), do: order == :eq
  defp holds?(:ne, order), do: order != :eq
  defp holds?(:lt, order), do: order == :lt
  defp holds?(:le, order), do: order != :gt
  defp holds?(:gt, order), do: order == :gt
  defp holds?(:ge, order), do: order != :lt

  defp parse_number!(text) do
    {number, ""} = Float.parse(text)
    number
  end

  defp number!(value, field) do
    case Float.parse(value) do
      {number, ""} -> number
      _ -> raise ArgumentError, "staged row's #{field} #{inspect(value)} is not a number"
    end
  end

  defp datetime!(value, field) do
    case parse_datetime(value) do
      {:ok, dt} -> dt
      :error -> raise ArgumentError, "staged row's #{field} #{inspect(value)} is not a datetime"
    end
  end

  # The date of a `YYYY-MM-DD` value, or of a datetime in UTC.
  defp day!(value, field) do
    if Regex.match?(@date, value) do
      Date.from_iso8601!(value)
    else
      value |> datetime!(field) |> DateTime.to_date()
    end
  end

  defp stamp!(value), do: datetime!(value, "SystemModstamp")

  # The API writes `+0000`; ISO 8601's extended form is `+00:00`.
  defp parse_datetime(value) when is_binary(value) do
    value = Regex.replace(~r/([+-]\d{2})(\d{2})\z/, value, "\\1:\\2")

    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, dt}
      {:error, _} -> :error
    end
  end

  defp parse_datetime(_value), do: :error
end
