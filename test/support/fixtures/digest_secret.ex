# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.Fixtures.DigestSecret do
  @moduledoc """
  Host-side secret providers for the `digest` operator's tests. Every
  value here is synthetic; a real host reads its secret from a secret
  store at call time.
  """

  @doc "The shared test-vector secret: 32 bytes of `k`."
  def key, do: String.duplicate("k", 32)

  @doc "A key built from `char`, so a test can tell two secrets apart."
  def key_of(char), do: String.duplicate(char, 32)

  @doc "A secret one byte short of the minimum."
  def short, do: String.duplicate("k", 31)

  @doc "Not a binary."
  def not_binary, do: 12_345

  @doc "A provider that cannot reach its store."
  def unavailable, do: raise("secret store unreachable")

  @doc "A secret read at call time, so a test can change it between calls."
  def current, do: Application.fetch_env!(:ash_discrete_business_events, :test_digest_secret)
end
