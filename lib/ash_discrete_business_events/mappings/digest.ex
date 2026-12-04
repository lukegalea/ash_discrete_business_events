# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Mappings.Digest do
  @moduledoc """
  The keyed digest behind the `digest` mapping operator.

  A digest lets the ledger say "these two events involve the same
  address" without holding the address: it is the lowercase hex
  HMAC-SHA256 of the normalised value, under a secret the host supplies.
  An unkeyed hash of an email or phone number can be reversed by guessing
  candidates; a keyed one cannot without the secret.

  ## The contract

    * `normalize: :email` — trim, then lowercase.
    * `normalize: :phone` — keep a leading `+`, drop every other
      non-digit.
    * `normalize: :none` — the value is used unchanged.
    * A nil or blank input (blank after normalisation) gives `nil`.
    * The output is lowercase hex, 64 characters.

  The same contract is implemented by `ash_mdm`, so a digest computed by
  either package compares equal to one computed by the other.

  ## The secret

  The secret is a `{module, function, args}` the host owns, declared on
  the operator (`secret: {MyApp.Secrets, :digest, []}`) or once for the
  package:

      config :ash_discrete_business_events, :digest_secret, {MyApp.Secrets, :digest, []}

  The function returns a binary of at least 32 bytes and is **called
  every time a digest is computed** — the secret is never compiled in,
  never cached here, and never stored on a mapping artifact (only the
  `{module, function, args}` is). A missing secret, a function that
  raises or returns anything but a binary, or a binary shorter than 32
  bytes is an error — never a silent unkeyed hash.

  Because the `{module, function, args}` of an operator-level secret
  lives on the stored artifact, who may write a `MappingVersion` decides
  which function gets called when the mapping runs. Hosts that let
  untrusted users author mapping versions should declare the secret in
  package configuration only.
  """

  @min_secret_bytes 32

  @type normalize :: :email | :phone | :none
  @type secret_mfa :: {module(), atom(), [term()]}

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
      normalised -> {:ok, normalised}
    end
  end

  def normalize(value, _normalize),
    do: {:error, "cannot digest a #{type_name(value)} — the source value must be a string"}

  defp do_normalize(value, :email), do: value |> String.trim() |> String.downcase()

  defp do_normalize(value, :phone) do
    trimmed = String.trim(value)
    digits = String.replace(trimmed, ~r/\D/u, "")

    cond do
      digits == "" -> ""
      String.starts_with?(trimmed, "+") -> "+" <> digits
      true -> digits
    end
  end

  defp do_normalize(value, :none) do
    if String.trim(value) == "", do: "", else: value
  end

  @doc """
  The digest of `value` under `secret`, called as a
  `{module, function, args}`.

  `{:ok, nil}` for a nil or blank input. The secret is still resolved
  first, so a missing or short secret is an error even when this value
  happens to be blank — a misconfiguration surfaces on the first run, not
  on the first row that has data.
  """
  @spec digest(term(), normalize(), secret_mfa() | nil) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def digest(value, normalize, secret) do
    with {:ok, key} <- fetch_secret(secret),
         {:ok, normalised} <- normalize(value, normalize) do
      {:ok, normalised && hmac(key, normalised)}
    end
  end

  @doc """
  Resolves the secret: `secret` when given, else the package's
  `:digest_secret` configuration. Calls the function now; returns the
  key or an error naming what is wrong.
  """
  @spec fetch_secret(secret_mfa() | nil) :: {:ok, binary()} | {:error, String.t()}
  def fetch_secret(nil) do
    case Application.get_env(:ash_discrete_business_events, :digest_secret) do
      nil ->
        {:error,
         "no digest secret: declare `secret: {module, function, args}` on the operator or " <>
           "configure `config :ash_discrete_business_events, :digest_secret, {module, function, args}` " <>
           "— a digest is never computed unkeyed"}

      configured ->
        fetch_secret(configured)
    end
  end

  def fetch_secret({module, function, args})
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

  def fetch_secret(other) do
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
