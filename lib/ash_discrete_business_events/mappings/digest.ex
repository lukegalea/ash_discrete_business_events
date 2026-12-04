# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Mappings.Digest do
  @moduledoc """
  The keyed `digest` mapping operator.

  A digest lets the ledger say "these two events involve the same
  address" without holding the address: it is the lowercase hex
  HMAC-SHA256 of the normalised value, under a secret the host supplies.
  An unkeyed hash of an email or phone number can be reversed by guessing
  candidates; a keyed one cannot without the secret.

  ## The contract

    * `normalize: :email` — trim, then lowercase.
    * `normalize: :phone` — E.164, `"+<digits>"`. See below.
    * `normalize: :none` — the value is used unchanged.
    * A nil or blank input (blank after normalisation, or a phone value
      with no digits at all, such as `"N/A"` or `"-"`) gives `nil`.
    * The output is lowercase hex, 64 characters.

  A digest computed by another implementation of this contract must
  follow the same rules, phone rules included, to compare equal. The
  vectors in `test/digest_test.exs` (secret `String.duplicate("k", 32)`)
  are the contract; `+1 416 555 0199`, `416-555-0199` and `1-416-555-0199`
  (default country code `"1"`) are one number and one digest.

  ### Phone numbers

    1. The value is trimmed. A value with no digits at all (`"N/A"`,
       `"TBD"`, `"none"`, `"-"`) gives `nil`: it carries no number, so
       it has no match key. Every other rule below applies only to a
       value that holds a digit.
    2. A leading label — letters, spaces and `.`, ending in `:`, as in
       `Tel: `, `Phone: ` or `Tel.: ` — is dropped.
    3. The number ends at the first extension marker — any letter (`x`,
       `ext`, `ext.`, `extension`), `#`, `;` (RFC 3966 `;ext=`) or `,` —
       and whatever follows is ignored. A value with no digits before
       the marker is refused (`x12`, or `Tel 416…` with no colon after
       the label).
    4. `(0)` — the national trunk zero written inside an international
       number, as in `+44 (0)20 7946 0000` — is removed.
    5. The number may hold only ASCII digits, spaces, `-`, `.`, `(`,
       `)`, `/` and one leading `+`; anything else (a `+` mid-string, a
       non-ASCII digit) is refused.
    6. With a leading `+` the digits are the E.164 number.
    7. Without one the number is national and needs
       `config :ash_discrete_business_events, :default_country_code, "1"`
       (`"1"`, `"+1"` or `1`; 1 to 3 digits; read at call time). With no
       default a national number is refused — the country is never
       guessed. A national number starting with an international dialling
       prefix (`00`, or `011` for country code 1) is refused: write it
       with `+`. The trunk prefix is dropped — a leading `1` before ten
       digits for country code 1; nothing for Italy (`39`), where the
       leading 0 is part of the number; one leading `0` otherwise — and
       `+<country code>` is put in front.
    8. Country code 1 numbers must have exactly 10 digits after the 1;
       any number must have 7 to 15 digits in all (the E.164 maximum).
       Integers are read through `to_string/1`, so they are national
       numbers.

  A refusal is an `{:error, message}`; the message never contains any
  part of the value, which is personal data.

  ## The secret

  The secret is a `{module, function, args}` the host owns, set once in
  its own configuration:

      config :ash_discrete_business_events, :digest_secret, {MyApp.Secrets, :digest, []}

  The function returns a binary of at least 32 bytes and is **called
  every time a digest is computed** — the secret is never compiled in,
  never cached here, and never stored on a mapping artifact. A missing
  secret, a function that raises or returns anything but a binary, or a
  binary shorter than 32 bytes is an error — never a silent unkeyed hash.

  The secret is config-only because a mapping version is data, and data
  must not choose a function for the system to run.
  """

  @min_secret_bytes 32

  @type normalize :: :email | :phone | :none

  @doc "The normalisations the `digest` operator accepts."
  @spec normalizations() :: [normalize()]
  def normalizations, do: [:email, :phone, :none]

  @doc "The shortest secret, in bytes, the operator accepts."
  @spec min_secret_bytes() :: pos_integer()
  def min_secret_bytes, do: @min_secret_bytes

  @doc """
  The normalised form of `value`, or `nil` when the input is nil or
  blank. Integers are read through `to_string/1`; any other non-binary is
  an error.
  """
  @spec normalize(term(), normalize()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def normalize(nil, _normalize), do: {:ok, nil}

  def normalize(value, normalize) when is_integer(value),
    do: normalize(to_string(value), normalize)

  def normalize(value, normalize) when is_binary(value) do
    case do_normalize(value, normalize) do
      "" -> {:ok, nil}
      {:error, _} = error -> error
      normalised -> {:ok, normalised}
    end
  end

  def normalize(value, _normalize),
    do: {:error, "cannot digest a #{type_name(value)} — the source value must be a string"}

  defp do_normalize(value, :email), do: value |> String.trim() |> String.downcase()

  defp do_normalize(value, :phone), do: normalize_phone(String.trim(value))

  defp do_normalize(value, :none) do
    if String.trim(value) == "", do: "", else: value
  end

  # E.164, in order: a value without a digit has no number (nil); drop a
  # leading label, cut at the extension marker, refuse anything that is
  # not a phone-number character, take the digits, then either accept the
  # international number (`+`) or complete a national one with the
  # configured country code. No error message carries any part of the value.
  defp any_digit, do: ~r/\p{Nd}/u
  defp leading_label, do: ~r/\A\p{L}[\p{L}\s.]*:\s*/u
  defp extension_marker, do: ~r/[\p{L}#;,]/u
  defp number_chars, do: ~r/\A\+?[0-9\s\-.()\/]*\z/u
  @max_digits 15
  @min_digits 7

  defp normalize_phone(trimmed) do
    if Regex.match?(any_digit(), trimmed),
      do: read_phone(Regex.replace(leading_label(), trimmed, "")),
      else: ""
  end

  defp read_phone(unlabelled) do
    [number | _extension] = Regex.split(extension_marker(), unlabelled, parts: 2)
    number = number |> String.replace("(0)", "") |> String.trim()
    digits = String.replace(number, ~r/[^0-9]/, "")

    cond do
      not Regex.match?(number_chars(), number) ->
        {:error,
         "cannot digest a phone number: it holds a character other than digits, spaces, " <>
           "- . ( ) / and one leading +"}

      digits == "" ->
        {:error,
         "cannot digest a phone number: it has no digits before its first letter or " <>
           "extension marker (a leading label ends in a colon, as in \"Tel: \")"}

      String.starts_with?(number, "+") ->
        validate_e164(digits)

      true ->
        national_to_e164(digits)
    end
  end

  defp national_to_e164(digits) do
    with {:ok, country_code} <- default_country_code(),
         :ok <- refuse_international_prefix(digits, country_code) do
      validate_e164(country_code <> strip_trunk_prefix(digits, country_code))
    end
  end

  defp default_country_code do
    case Application.get_env(:ash_discrete_business_events, :default_country_code) do
      nil ->
        {:error,
         "cannot digest a phone number without a country code: write it with a leading +, " <>
           "or configure :default_country_code"}

      setting ->
        parse_country_code(setting)
    end
  end

  defp parse_country_code(setting) when is_integer(setting) and setting > 0,
    do: parse_country_code(Integer.to_string(setting))

  defp parse_country_code(setting) when is_binary(setting) do
    case Regex.run(~r/\A\+?([1-9][0-9]{0,2})\z/, setting) do
      [_, country_code] -> {:ok, country_code}
      nil -> invalid_country_code()
    end
  end

  defp parse_country_code(_setting), do: invalid_country_code()

  defp invalid_country_code do
    {:error,
     ":default_country_code must be 1 to 3 digits with no leading zero, written \"1\", " <>
       "\"+1\" or 1 (an integer)"}
  end

  defp refuse_international_prefix(digits, country_code) do
    if String.starts_with?(digits, "00") or
         (country_code == "1" and String.starts_with?(digits, "011")) do
      {:error,
       "cannot digest a phone number written with an international dialling prefix: " <>
         "write it with a leading + instead"}
    else
      :ok
    end
  end

  # NANP: a leading 1 before ten digits. Italy: the leading 0 is part of
  # the number. Everywhere else: one leading 0.
  defp strip_trunk_prefix("1" <> rest, "1") when byte_size(rest) == 10, do: rest
  defp strip_trunk_prefix(digits, "39"), do: digits
  defp strip_trunk_prefix("0" <> rest, country_code) when country_code != "1", do: rest
  defp strip_trunk_prefix(digits, _country_code), do: digits

  defp validate_e164("1" <> national) when byte_size(national) != 10,
    do: {:error, "cannot digest a phone number: a +1 number has exactly 10 digits after the 1"}

  defp validate_e164(digits)
       when byte_size(digits) < @min_digits or byte_size(digits) > @max_digits,
       do: {:error, "cannot digest a phone number: it must have 7 to 15 digits in all"}

  defp validate_e164(digits), do: "+" <> digits

  @doc """
  The digest of `value` under the configured secret.

  `{:ok, nil}` for a nil or blank input. The secret is still resolved
  first, so a missing or short secret is an error even when this value
  happens to be blank — a misconfiguration surfaces on the first run, not
  on the first row that has data.
  """
  @spec digest(term(), normalize()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def digest(value, normalize) do
    with {:ok, key} <- fetch_secret(),
         {:ok, normalised} <- normalize(value, normalize) do
      {:ok, normalised && hmac(key, normalised)}
    end
  end

  @doc """
  Resolves the secret from the package's `:digest_secret` configuration.
  Calls the function now; returns the key or an error naming what is
  wrong.
  """
  @spec fetch_secret() :: {:ok, binary()} | {:error, String.t()}
  def fetch_secret do
    case Application.get_env(:ash_discrete_business_events, :digest_secret) do
      nil ->
        {:error,
         "no digest secret: configure " <>
           "`config :ash_discrete_business_events, :digest_secret, {module, function, args}` " <>
           "— a digest is never computed unkeyed"}

      configured ->
        resolve(configured)
    end
  end

  defp resolve({module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args) do
    case call(module, function, args) do
      {:ok, key} when is_binary(key) and byte_size(key) >= @min_secret_bytes ->
        {:ok, key}

      {:ok, key} when is_binary(key) ->
        {:error,
         "digest secret from #{inspect(module)}.#{function}/#{length(args)} is too short " <>
           "(#{byte_size(key)} bytes; at least #{@min_secret_bytes} required)"}

      {:ok, other} ->
        {:error,
         "digest secret from #{inspect(module)}.#{function}/#{length(args)} must be a binary " <>
           "of at least #{@min_secret_bytes} bytes; got #{type_name(other)}"}

      {:error, reason} ->
        {:error,
         "digest secret from #{inspect(module)}.#{function}/#{length(args)} is unavailable: " <>
           reason}
    end
  end

  defp resolve(other) do
    {:error, "digest secret must be a {module, function, args}; got #{inspect(other)}"}
  end

  defp call(module, function, args) do
    if Code.ensure_loaded?(module) and function_exported?(module, function, length(args)) do
      try do
        {:ok, apply(module, function, args)}
      rescue
        error -> {:error, "raised #{inspect(error.__struct__)}"}
      catch
        kind, _ -> {:error, "#{kind}"}
      end
    else
      {:error, "the function is not defined"}
    end
  end

  defp hmac(key, value) do
    :hmac |> :crypto.mac(:sha256, key, value) |> Base.encode16(case: :lower)
  end

  defp type_name(value) when is_map(value), do: "map"
  defp type_name(value) when is_list(value), do: "list"
  defp type_name(value) when is_boolean(value), do: "boolean"
  defp type_name(value) when is_atom(value), do: "atom"
  defp type_name(value) when is_tuple(value), do: "tuple"
  defp type_name(value) when is_function(value), do: "function"
  defp type_name(_value), do: "term"
end
