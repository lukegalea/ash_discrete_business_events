# SPDX-FileCopyrightText: 2026 ash_discrete_business_events contributors <https://github.com/lukegalea/ash_discrete_business_events>
#
# SPDX-License-Identifier: MIT

defmodule AshDiscreteBusinessEvents.DigestTest do
  @moduledoc """
  The keyed `digest` mapping operator: the three test vectors of the
  digest contract, the normalisations, the secret's call-time resolution
  and refusal, and the personal-data guard's one exception (a
  `_digest` target written by the `digest` operator).

  The vectors are shared with `ash_mdm`, which implements the same
  contract, so a digest computed by either package compares equal.
  Secret: `String.duplicate("k", 32)`; each digest is the lowercase hex
  HMAC-SHA256 of the normalised value (cross-checked with
  `openssl dgst -sha256 -hmac`).

  ## The phone contract

  `normalize: :phone` is E.164 (`"+<digits>"`, secret as above, digests
  cross-checked with `printf %s <value> | openssl dgst -sha256 -hmac`):

    * `+1 416 555 0199`, `416-555-0199` and `1-416-555-0199` (default
      country code `"1"`), with an extension — `+1 416 555 0199 ext. 12`,
      `416.555.0199 x12`, `+1-416-555-0199;ext=12` — and with a leading
      label — `Tel: 416-555-0199`, `Phone: +1 416 555 0199` — all give
      `+14165550199`, digest `a65dced4…44c0`.
    * `+44 (0)20 7946 0000` and `020 7946 0000` (default `"44"`) give
      `+442079460000`, digest `290cd181…6521`.
    * A value with no digits at all (`N/A`, `TBD`, `none`, `-`) gives
      `nil`: no digest, and the row still maps.
    * A national number with no `:default_country_code` is refused, as are
      values whose digits cannot be read as one number; refusal messages
      never echo the input.

  A digest computed by another implementation of the contract must follow
  the same rules to compare equal.
  """

  # Application env (the package-level secret) is global.
  use ExUnit.Case, async: false

  alias AshDiscreteBusinessEvents.Fixtures.DigestSecret
  alias AshDiscreteBusinessEvents.Info
  alias AshDiscreteBusinessEvents.Mappings.Compiler
  alias AshDiscreteBusinessEvents.Mappings.Digest

  @secret {DigestSecret, :key, []}

  # {normalize, input, normalised value, expected digest}
  @vectors [
    {:email, "  Jane.Doe@Example.COM ", "jane.doe@example.com",
     "a7a5e5854a251683ffa032c41afbb970213105c294c3349b502d56ea32d89a42"},
    {:phone, " +1 (555) 010-0199 ", "+15550100199",
     "d9f95a9f02f3b6347da530976fc2ee5496d032b4aaaf2ec200cfcc2e5b64beea"},
    {:none, "Synthetic Value 42", "Synthetic Value 42",
     "f2784317156bec33396ff2924df4d8803eee912671d4b50c402cecc22446fa9b"}
  ]

  # The phone contract in vectors (default country code "1" for the
  # national spellings): every spelling of one number gives one E.164
  # value and therefore one digest.
  @nanp_digest "a65dced4a97c1b0a4cd2298d8d92952a6083e48746549b665f7c3a03702544c0"
  @nanp_spellings [
    "+1 416 555 0199",
    "416-555-0199",
    "1-416-555-0199",
    "+1 416 555 0199 ext. 12",
    "416.555.0199 x12",
    "+1-416-555-0199;ext=12",
    "Tel: 416-555-0199",
    "Phone: +1 416 555 0199"
  ]

  # Default country code "44": the national trunk zero, written inside
  # the international number or as the national prefix, is not part of E.164.
  @uk_digest "290cd181a149eb35649a39089f65cdcb82438248a6c643ca0d1acd18158e6521"

  # Every test starts with the vector secret configured and puts the
  # application env back as it found it.
  setup do
    previous = Application.fetch_env(:ash_discrete_business_events, :digest_secret)
    put_secret(@secret)

    on_exit(fn ->
      case previous do
        {:ok, value} -> put_secret(value)
        :error -> Application.delete_env(:ash_discrete_business_events, :digest_secret)
      end

      Application.delete_env(:ash_discrete_business_events, :test_digest_secret)
    end)
  end

  defp put_secret(value),
    do: Application.put_env(:ash_discrete_business_events, :digest_secret, value)

  # Runs `fun` with :default_country_code set to `value`, restoring the
  # application env afterwards (also when `fun` raises).
  defp with_default_country_code(value, fun) do
    previous = Application.fetch_env(:ash_discrete_business_events, :default_country_code)
    Application.put_env(:ash_discrete_business_events, :default_country_code, value)

    on_exit(fn -> restore_default_country_code(previous) end)

    try do
      fun.()
    after
      restore_default_country_code(previous)
    end
  end

  defp restore_default_country_code({:ok, value}),
    do: Application.put_env(:ash_discrete_business_events, :default_country_code, value)

  defp restore_default_country_code(:error),
    do: Application.delete_env(:ash_discrete_business_events, :default_country_code)

  defmodule Host.Digests do
    use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

    business_events do
      source :s do
        region(:us)
        stream(:t)
      end

      mapping :contact_seen do
        source {:s, :t}

        map(:occurred_at, from: "At", type: :utc_datetime_usec)

        digest(:email_digest,
          from: "Email",
          normalize: :email
        )

        digest(:phone_digest,
          from: "Phone",
          normalize: :phone
        )

        digest(:handle_digest,
          from: "Handle",
          normalize: :none
        )
      end
    end
  end

  defp payload(overrides \\ %{}) do
    Map.merge(
      %{
        "At" => "2026-10-01T14:03:00.000+0000",
        "Email" => "  Jane.Doe@Example.COM ",
        "Phone" => " +1 (555) 010-0199 ",
        "Handle" => "Synthetic Value 42"
      },
      overrides
    )
  end

  defp contact_artifact,
    do: Host.Digests |> Info.mapping(:contact_seen) |> Compiler.compile() |> elem(0)

  defp digest_artifact(target, normalize, extra \\ %{}) do
    op =
      %{
        "op" => "digest",
        "target" => target,
        "from" => "V",
        "normalize" => normalize,
        "type" => "string"
      }
      |> Map.merge(extra)

    %{
      "mapping_name" => "contact_seen",
      "source" => ["s", "t"],
      "ops" => [
        %{
          "op" => "map",
          "target" => "occurred_at",
          "from" => "At",
          "type" => "utc_datetime_usec"
        },
        op
      ]
    }
  end

  defp run_digest(artifact, value) do
    Compiler.run(artifact, %{"At" => "2026-10-01T14:03:00.000+0000", "V" => value})
  end

  describe "the test vectors" do
    for {normalize, input, normalised, expected} <- @vectors do
      test "#{normalize}: #{inspect(input)} → #{String.slice(expected, 0, 12)}…" do
        assert {:ok, unquote(normalised)} = Digest.normalize(unquote(input), unquote(normalize))

        assert {:ok, unquote(expected)} =
                 Digest.digest(unquote(input), unquote(normalize))
      end
    end

    test "the operator writes the same digests into a mapping's data" do
      assert {:ok, canonical} = Compiler.run(contact_artifact(), payload())

      assert canonical.data == %{
               "email_digest" => elem(Enum.at(@vectors, 0), 3),
               "phone_digest" => elem(Enum.at(@vectors, 1), 3),
               "handle_digest" => elem(Enum.at(@vectors, 2), 3)
             }
    end

    test "the digest is lowercase hex of 64 characters" do
      {:ok, digest} = Digest.digest("a@example.com", :email)
      assert digest =~ ~r/\A[0-9a-f]{64}\z/
    end
  end

  describe "normalisation" do
    test "email trims and lowercases; two spellings of one address digest equal" do
      assert Digest.digest("A@B.com", :email) ==
               Digest.digest("\ta@b.COM\n", :email)

      refute Digest.digest("a@b.com", :email) ==
               Digest.digest("a@c.com", :email)
    end

    test "phone is E.164: one number, however it is written, gives one value" do
      with_default_country_code("1", fn ->
        for input <- @nanp_spellings do
          assert {:ok, "+14165550199"} = Digest.normalize(input, :phone), inspect(input)
          assert {:ok, @nanp_digest} = Digest.digest(input, :phone), inspect(input)
        end
      end)

      # International numbers need no default.
      assert {:ok, "+14165550199"} = Digest.normalize("+1 416 555 0199 ext. 12", :phone)
      assert {:ok, "+15550100199"} = Digest.normalize("  +1 555 010 0199\n", :phone)
      assert {:ok, "+15550100199"} = Digest.normalize("+1 555-010.0199", :phone)
    end

    test "phone drops the extension at the first marker; whatever follows is ignored" do
      for tail <- [" x12", " ext 12", " ext. 12", " extension 12", "#12", ";ext=12", ",12", "p9"] do
        assert {:ok, "+14165550199"} = Digest.normalize("+1 416 555 0199" <> tail, :phone),
               inspect(tail)
      end

      assert {:error, message} = Digest.normalize("x12", :phone)
      assert message =~ "digits before"
      assert {:error, _} = Digest.normalize("ext. 12 +1 416 555 0199", :phone)
    end

    test "phone drops a leading label that ends in a colon" do
      with_default_country_code("1", fn ->
        for input <- [
              "Tel: 416-555-0199",
              "Tel:416-555-0199",
              "Tel.: 416 555 0199",
              "Phone: +1 416 555 0199",
              "TEL:+1 (416) 555-0199",
              "Mobile phone: 1-416-555-0199 ext. 12"
            ] do
          assert {:ok, "+14165550199"} = Digest.normalize(input, :phone), inspect(input)
          assert {:ok, @nanp_digest} = Digest.digest(input, :phone), inspect(input)
        end

        # Without the colon the letters are not a label: the digits after
        # them cannot be read as the number, so the value is refused.
        assert {:error, message} = Digest.normalize("Tel 416-555-0199", :phone)
        assert message =~ "colon"
        refute message =~ "416"
      end)

      # A label does not supply a country: a national number still needs
      # the default.
      assert {:error, message} = Digest.normalize("Tel: 416-555-0199", :phone)
      assert message =~ ":default_country_code"
      assert {:ok, "+14165550199"} = Digest.normalize("Tel: +1 416 555 0199", :phone)
    end

    test "phone: a value with no digits at all is nil, with or without a default country code" do
      placeholders = [
        "N/A",
        "n/a",
        "TBD",
        "none",
        "-",
        "--",
        "Tel:",
        "ext.",
        "unknown",
        "+ ( ) -"
      ]

      for input <- placeholders do
        assert {:ok, nil} = Digest.normalize(input, :phone), inspect(input)
        assert {:ok, nil} = Digest.digest(input, :phone), inspect(input)
      end

      with_default_country_code("1", fn ->
        for input <- placeholders do
          assert {:ok, nil} = Digest.digest(input, :phone), inspect(input)
        end
      end)
    end

    test "phone: a placeholder maps the row with no phone digest, never failing it" do
      for input <- ["N/A", "TBD", "none", "-"] do
        assert {:ok, canonical} = Compiler.run(contact_artifact(), payload(%{"Phone" => input}))
        refute Map.has_key?(canonical.data, "phone_digest"), inspect(input)
        assert Map.has_key?(canonical.data, "email_digest")
      end
    end

    test "phone removes the national trunk zero written inside an international number" do
      assert {:ok, "+442079460000"} = Digest.normalize("+44 (0)20 7946 0000", :phone)

      with_default_country_code("44", fn ->
        assert {:ok, "+442079460000"} = Digest.normalize("020 7946 0000", :phone)
        assert {:ok, @uk_digest} = Digest.digest("+44 (0)20 7946 0000", :phone)
        assert {:ok, @uk_digest} = Digest.digest("020 7946 0000", :phone)
      end)
    end

    test "phone: a national number without :default_country_code is refused, never guessed" do
      for input <- ["416-555-0199", "1-416-555-0199", "020 7946 0000"] do
        assert {:error, message} = Digest.normalize(input, :phone)
        assert message =~ "country code"
        assert message =~ ":default_country_code"
        refute message =~ "555"
        refute message =~ "7946"
      end

      # An integer is read as a national number.
      assert {:error, message} = Digest.normalize(4_165_550_199, :phone)
      assert message =~ ":default_country_code"
    end

    test "phone: the default country code is read at call time and accepts 1, +1 or 1 as an integer" do
      for setting <- ["1", "+1", 1] do
        with_default_country_code(setting, fn ->
          assert {:ok, "+14165550199"} = Digest.normalize("416-555-0199", :phone)
          assert {:ok, "+14165550199"} = Digest.normalize(4_165_550_199, :phone)
        end)
      end
    end

    test "phone: an invalid :default_country_code is refused, naming the key" do
      for setting <- ["", "0", "1234", "+", "abc", "1 1", :one, 1.5, -1, 0] do
        with_default_country_code(setting, fn ->
          assert {:error, message} = Digest.normalize("416-555-0199", :phone)
          assert message =~ ":default_country_code"
        end)
      end
    end

    test "phone: trunk prefixes follow the country code" do
      with_default_country_code("39", fn ->
        # Italy keeps the leading 0: it is part of the number.
        assert {:ok, "+390212345678"} = Digest.normalize("02 1234 5678", :phone)
      end)

      with_default_country_code("33", fn ->
        assert {:ok, "+33123456789"} = Digest.normalize("01 23 45 67 89", :phone)
        # Only one leading zero is a trunk prefix; "00" is an international prefix.
        assert {:error, _} = Digest.normalize("001 23 45 67 89", :phone)
      end)
    end

    test "phone: malformed numbers are refused, and the message never echoes the input" do
      with_default_country_code("1", fn ->
        for input <- [
              "+1 416 555+0199",
              "1+416 555 0199",
              "+1 416 555 01",
              "+1234567890123456",
              "+123456",
              "+1 416 555 019",
              "+1 416 555 01999",
              "416 555 019",
              "1 416 555 01999",
              "00 44 20 7946 0000",
              "011 44 20 7946 0000",
              "+1 416 555 0199 $",
              "416_555_0199",
              "+1 ٤١٦ ٥٥٥ ٠١٩٩"
            ] do
          assert {:error, message} = Digest.normalize(input, :phone), inspect(input)
          assert {:error, ^message} = Digest.digest(input, :phone)

          for run <- Regex.scan(~r/\d{3,}/, input) do
            refute message =~ hd(run), inspect(input)
          end
        end
      end)
    end

    test "phone: 011 is only an international prefix for country code 1" do
      with_default_country_code("1", fn ->
        assert {:error, message} = Digest.normalize("011 44 20 7946 0000", :phone)
        assert message =~ "+"
      end)

      with_default_country_code("44", fn ->
        assert {:ok, "+4411234567"} = Digest.normalize("011 234 567", :phone)
        assert {:error, _} = Digest.normalize("00 1 416 555 0199", :phone)
      end)
    end

    test "a refused phone number fails the mapping run cleanly" do
      artifact = digest_artifact("phone_digest", "phone")
      assert {:error, reason} = run_digest(artifact, "416-555-0199")
      assert inspect(reason) =~ ":default_country_code"
      refute inspect(reason) =~ "555"
    end

    test ":none leaves the value untouched, case and spaces included" do
      assert {:ok, " Mixed Case "} = Digest.normalize(" Mixed Case ", :none)
    end

    test "nil and blank input give nil, whatever the normalisation" do
      for normalize <- [:email, :phone, :none], input <- [nil, "", "   ", "\n"] do
        assert {:ok, nil} = Digest.digest(input, normalize)
      end

      assert {:ok, nil} = Digest.digest("+ ( ) -", :phone)
    end

    test "a blank value writes nothing into the mapping's data (no silent nils)" do
      assert {:ok, canonical} =
               Compiler.run(contact_artifact(), payload(%{"Email" => "  ", "Phone" => nil}))

      assert Map.keys(canonical.data) == ["handle_digest"]
    end

    test "a value that is not text is refused" do
      assert {:error, message} = Digest.digest(%{"a" => 1}, :email)
      assert message =~ "cannot digest a map"
    end
  end

  describe "the secret" do
    test "is called every time a digest is computed, never cached" do
      put_secret({DigestSecret, :current, []})

      Application.put_env(
        :ash_discrete_business_events,
        :test_digest_secret,
        DigestSecret.key_of("a")
      )

      {:ok, first} = Digest.digest("x@example.com", :email)

      Application.put_env(
        :ash_discrete_business_events,
        :test_digest_secret,
        DigestSecret.key_of("b")
      )

      {:ok, second} = Digest.digest("x@example.com", :email)

      refute first == second
    end

    test "args reach the function" do
      put_secret({DigestSecret, :key_of, ["k"]})
      assert {:ok, digest} = Digest.digest("x", :none)
      put_secret(@secret)
      assert {:ok, ^digest} = Digest.digest("x", :none)
    end

    test "the run takes the configured secret, for an artifact with no secret of its own" do
      artifact = digest_artifact("email_digest", "email")

      assert {:ok, %{data: %{"email_digest" => digest}}} =
               run_digest(artifact, " Jane.Doe@Example.COM ")

      assert digest == elem(Enum.at(@vectors, 0), 3)
    end

    test "the artifact carries no secret and survives the database round-trip" do
      artifact = contact_artifact()
      refute inspect(artifact) =~ DigestSecret.key()
      refute inspect(artifact) =~ "DigestSecret"

      stored = artifact |> Jason.encode!() |> Jason.decode!()
      assert stored == artifact
      assert Compiler.hash(stored) == Compiler.hash(artifact)
      assert {:ok, canonical} = Compiler.run(stored, payload())
      assert canonical.data["phone_digest"] == elem(Enum.at(@vectors, 1), 3)
    end

    test "none configured: the run fails, naming the remedy" do
      Application.delete_env(:ash_discrete_business_events, :digest_secret)

      assert {:error, message} =
               run_digest(digest_artifact("email_digest", "email"), "a@example.com")

      assert message =~ "no digest secret"
      assert message =~ "never computed unkeyed"
    end

    test "none configured: a blank value does not hide the misconfiguration" do
      Application.delete_env(:ash_discrete_business_events, :digest_secret)
      assert {:error, message} = run_digest(digest_artifact("email_digest", "email"), "  ")
      assert message =~ "no digest secret"
    end

    test "a short secret fails the run" do
      put_secret({DigestSecret, :short, []})

      assert {:error, message} =
               run_digest(digest_artifact("email_digest", "email"), "a@example.com")

      assert message =~ "too short (31 bytes; at least 32 required)"
    end

    test "a configured value that is not a {module, function, args} fails the run" do
      put_secret("hunter2")
      assert {:error, message} = Digest.digest("x", :none)
      assert message =~ "must be a {module, function, args}"
    end

    test "a secret that is not a binary fails the run" do
      put_secret({DigestSecret, :not_binary, []})
      assert {:error, message} = Digest.digest("x", :none)
      assert message =~ "must be a binary"
    end

    test "a provider that raises or is not defined fails the run, without echoing anything" do
      put_secret({DigestSecret, :unavailable, []})
      assert {:error, raised} = Digest.digest("x", :none)
      assert raised =~ "unavailable"
      refute raised =~ "unreachable"

      put_secret({DigestSecret, :nope, []})
      assert {:error, missing} = Digest.digest("x", :none)
      assert missing =~ "not defined"
    end
  end

  describe "the personal-data guard" do
    test "a plaintext value into `email` is refused at compile time" do
      assert_raise Spark.Error.DslError, ~r/looks like direct personal data/, fn ->
        defmodule Host.PlainEmail do
          use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

          business_events do
            source :s do
              region(:us)
              stream(:t)
            end

            mapping :m do
              source {:s, :t}
              map(:email, from: "Email", type: :string)
              map(:occurred_at, from: "At", type: :utc_datetime_usec)
            end
          end
        end
      end
    end

    test "a digest into `email` is refused: the target must end in `_digest`" do
      assert_raise Spark.Error.DslError,
                   ~r/digest on `email`: the target name must end in `_digest`/,
                   fn ->
                     defmodule Host.DigestIntoEmail do
                       use AshDiscreteBusinessEvents,
                         domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

                       business_events do
                         source :s do
                           region(:us)
                           stream(:t)
                         end

                         mapping :m do
                           source {:s, :t}

                           digest(:email,
                             from: "Email",
                             normalize: :email
                           )

                           map(:occurred_at, from: "At", type: :utc_datetime_usec)
                         end
                       end
                     end
                   end
    end

    test "a digest into any target not ending in `_digest` is refused" do
      assert_raise Spark.Error.DslError,
                   ~r/digest on `contact_hash`: the target name must end in `_digest`/,
                   fn ->
                     defmodule Host.DigestIntoHash do
                       use AshDiscreteBusinessEvents,
                         domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

                       business_events do
                         source :s do
                           region(:us)
                           stream(:t)
                         end

                         mapping :m do
                           source {:s, :t}
                           digest(:contact_hash, from: "Email", normalize: :email)
                           map(:occurred_at, from: "At", type: :utc_datetime_usec)
                         end
                       end
                     end
                   end
    end

    test "a plain copy into `email_digest` is refused at compile time" do
      assert_raise Spark.Error.DslError,
                   ~r/`email_digest` carries a keyed digest's name of direct personal data, but is written by map/,
                   fn ->
                     defmodule Host.CopyIntoDigest do
                       use AshDiscreteBusinessEvents,
                         domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

                       business_events do
                         source :s do
                           region(:us)
                           stream(:t)
                         end

                         mapping :m do
                           source {:s, :t}
                           map(:email_digest, from: "Email", type: :string)
                           map(:occurred_at, from: "At", type: :utc_datetime_usec)
                         end
                       end
                     end
                   end
    end

    test "other operators are refused under a digest's name too" do
      assert_raise Spark.Error.DslError,
                   ~r/`phone_digest` carries a keyed digest's name.*constant/,
                   fn ->
                     defmodule Host.ConstantIntoDigest do
                       use AshDiscreteBusinessEvents,
                         domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

                       business_events do
                         source :s do
                           region(:us)
                           stream(:t)
                         end

                         mapping :m do
                           source {:s, :t}
                           constant(:phone_digest, value: "+15550100199")
                           map(:occurred_at, from: "At", type: :utc_datetime_usec)
                         end
                       end
                     end
                   end
    end

    test "a stored artifact with a digest into a non-`_digest` target fails validation" do
      artifact = digest_artifact("email", "email")
      assert {:error, [problem]} = Compiler.verify(artifact)
      assert problem =~ "the target name must end in `_digest`"
      assert {:error, _} = run_digest(artifact, "a@example.com")
    end

    test "a digest with an unknown normalisation fails validation" do
      assert {:error, [problem]} = Compiler.verify(digest_artifact("email_digest", "uppercase"))
      assert problem =~ "normalize must be one of"
    end

    test "a stored artifact that carries a `secret` on a digest op fails validation" do
      for secret <- [
            %{"module" => "Elixir.System", "function" => "cmd", "args" => ["true", []]},
            %{
              "module" => "Elixir.AshDiscreteBusinessEvents.Fixtures.DigestSecret",
              "function" => "key",
              "args" => []
            },
            "hunter2",
            nil
          ] do
        artifact = digest_artifact("email_digest", "email", %{"secret" => secret})

        assert {:error, [problem]} = Compiler.verify(artifact)
        assert problem =~ "carries no `secret`"
        assert problem =~ ":digest_secret"
      end
    end

    test "non-personal targets are unaffected, and `unmapped_because` still names a gap" do
      defmodule Host.Unaffected do
        use AshDiscreteBusinessEvents, domains: [AshDiscreteBusinessEvents.Fixtures.Domain]

        business_events do
          source :s do
            region(:us)
            stream(:t)
          end

          mapping :m do
            source {:s, :t}
            map(:payload_digest, from: "Checksum", type: :string)
            map(:occurred_at, from: "At", type: :utc_datetime_usec)
            unmapped_because(:email_digest, "not needed here")
          end
        end
      end

      assert Info.mapping(Host.Unaffected, :m)
    end
  end
end
