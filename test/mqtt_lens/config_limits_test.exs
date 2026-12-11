defmodule MqttLens.ConfigLimitsTest do
  @moduledoc """
  The `[limits]` table of `mqtt-lens.toml` and the startup checks (ml-mna.2).

  Specs: architecture/resource-safety.md (`[limits]` table, Startup checks of
  the limits, Ingest byte bound, Byte budget rules).

  Contract under test:

    * `MqttLens.Config.Limits.load!(settings)` takes the full parsed settings
      (string keys, the optional `"limits"` key holds the table). It returns a
      map or struct with the 8 limit keys as atoms and the derived
      `max_packet_bytes` (= max_payload_bytes + max_topic_bytes + 1 024).
    * `Limits.overhead_bytes/0` is 640 and `Limits.packet_margin_bytes/0` is 1 024.
    * An unknown key, a non-integer value or a value out of range raises
      `MqttLens.Config.Error` that names the key. All errors are in one message.
    * Check 1 (store floor): byte_budget >= max_topics x (2 x 640 + 2 x
      max_topic_bytes) + (640 + max_topic_bytes + max_payload_bytes). The
      error names max_topics, max_topic_bytes and byte_budget.
    * Check 2 (ingest bound): ingest_queue_max x max_packet_bytes <=
      byte_budget. The error names ingest_queue_max, max_packet_bytes and
      byte_budget.
    * Prod `config/runtime.exs` puts the result in `:mqtt_lens, :limits`.
  """
  use ExUnit.Case, async: false

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Config
  alias MqttLens.Config.Limits

  @project_root Path.expand("../..", __DIR__)
  @runtime_exs Path.join(@project_root, "config/runtime.exs")

  @max_byte_budget 17_179_869_184

  @defaults %{
    max_topics: 50_000,
    max_topic_bytes: 1_024,
    max_payload_bytes: 262_144,
    history_per_topic: 50,
    byte_budget: 268_435_456,
    batch_max: 500,
    batch_interval_ms: 250,
    ingest_queue_max: 1_000
  }

  # {key atom, min, max, extra settings so that the startup checks pass at min and max}
  @ranges [
    {:max_topics, 1, 1_000_000, %{"byte_budget" => @max_byte_budget}},
    {:max_topic_bytes, 16, 65_535, %{"byte_budget" => @max_byte_budget}},
    {:max_payload_bytes, 1_024, 16_777_216, %{"byte_budget" => @max_byte_budget}},
    {:history_per_topic, 1, 1_000, %{}},
    {:byte_budget, 1_048_576, @max_byte_budget,
     %{
       "max_topics" => 1,
       "max_topic_bytes" => 16,
       "max_payload_bytes" => 1_024,
       "ingest_queue_max" => 100
     }},
    {:batch_max, 1, 10_000, %{}},
    {:batch_interval_ms, 50, 5_000, %{}},
    {:ingest_queue_max, 100, 1_000_000,
     %{
       "byte_budget" => @max_byte_budget,
       "max_topic_bytes" => 16,
       "max_payload_bytes" => 1_024
     }}
  ]

  defp limits(table), do: Limits.load!(%{"limits" => table})

  defp take(result), do: Map.take(result, Map.keys(@defaults) ++ [:max_packet_bytes])

  defp error(table) do
    error = assert_raise Config.Error, fn -> limits(table) end
    Exception.message(error)
  end

  describe "criterion 4: defaults" do
    test "no [limits] gives all 8 defaults and max_packet_bytes 264 192" do
      assert take(Limits.load!(%{})) == Map.put(@defaults, :max_packet_bytes, 264_192)
    end

    test "an empty [limits] table gives the defaults" do
      assert take(limits(%{})) == Map.put(@defaults, :max_packet_bytes, 264_192)
    end

    test "the constants are 640 and 1 024" do
      assert Limits.overhead_bytes() == 640
      assert Limits.packet_margin_bytes() == 1_024
    end

    test "max_packet_bytes is max_payload_bytes + max_topic_bytes + 1 024" do
      result = limits(%{"max_payload_bytes" => 65_536, "max_topic_bytes" => 512})
      assert result.max_packet_bytes == 65_536 + 512 + 1_024
    end

    test "a value in the table replaces only its default" do
      result = limits(%{"history_per_topic" => 10})

      assert take(result) ==
               %{@defaults | history_per_topic: 10} |> Map.put(:max_packet_bytes, 264_192)
    end
  end

  describe "criterion 4: each key at min and max is accepted" do
    for {atom, min, max, extra} <- @ranges do
      @atom atom
      @key Atom.to_string(atom)
      @min min
      @max max
      @extra extra

      test "#{atom} at its min #{min}" do
        result = limits(Map.put(@extra, @key, @min))
        assert Map.fetch!(result, @atom) == @min
      end

      test "#{atom} at its max #{max}" do
        result = limits(Map.put(@extra, @key, @max))
        assert Map.fetch!(result, @atom) == @max
      end
    end
  end

  describe "criterion 4: bad values stop startup" do
    for {atom, min, max, extra} <- @ranges do
      @key Atom.to_string(atom)
      @min min
      @max max
      @extra extra

      test "#{atom} at min-1 stops" do
        assert error(Map.put(@extra, @key, @min - 1)) =~ @key
      end

      test "#{atom} at max+1 stops" do
        assert error(Map.put(@extra, @key, @max + 1)) =~ @key
      end

      test "#{atom} as a float stops" do
        assert error(Map.put(@extra, @key, @min * 1.0)) =~ @key
      end

      test "#{atom} as a string stops" do
        assert error(Map.put(@extra, @key, Integer.to_string(@min))) =~ @key
      end
    end

    test "a boolean or a list stops" do
      assert error(%{"batch_max" => true}) =~ "batch_max"
      assert error(%{"batch_max" => [500]}) =~ "batch_max"
    end

    test "an unknown key stops" do
      assert error(%{"max_messages" => 10}) =~ "max_messages"
    end

    test "max_packet_bytes is derived, not a key of the table" do
      assert error(%{"max_packet_bytes" => 264_192}) =~ "max_packet_bytes"
    end

    test "[limits] that is not a table stops" do
      error = assert_raise Config.Error, fn -> Limits.load!(%{"limits" => 5}) end
      assert Exception.message(error) =~ "limits"
    end

    test "all errors are in one message" do
      message = error(%{"max_topics" => 0, "batch_max" => "x", "max_messages" => 1})
      assert message =~ "max_topics"
      assert message =~ "batch_max"
      assert message =~ "max_messages"
    end
  end

  describe "criterion 4a: startup check 1 (store floor)" do
    test "the spec example config stops with an error that names the three keys" do
      message =
        error(%{
          "max_topics" => 1_000_000,
          "max_topic_bytes" => 1_024,
          "byte_budget" => 268_435_456
        })

      assert message =~ "max_topics"
      assert message =~ "max_topic_bytes"
      assert message =~ "byte_budget"
    end

    # Floor with the other defaults: 50 000 x (1 280 + 2 048) + (640 + 1 024 + 262 144)
    # = 166 400 000 + 263 808 = 166 663 808. ingest_queue_max 100 keeps check 2
    # (100 x 264 192 = 26 419 200) below the budget.
    @floor 166_663_808

    test "byte_budget exactly at the floor is accepted" do
      result = limits(%{"byte_budget" => @floor, "ingest_queue_max" => 100})
      assert result.byte_budget == @floor
    end

    test "byte_budget one byte below the floor stops" do
      message = error(%{"byte_budget" => @floor - 1, "ingest_queue_max" => 100})
      assert message =~ "max_topics"
      assert message =~ "max_topic_bytes"
      assert message =~ "byte_budget"
    end

    test "the floor uses max_topics, max_topic_bytes and max_payload_bytes" do
      # 1 000 x (1 280 + 2 x 512) + (640 + 512 + 4 096) = 2 304 000 + 5 248 = 2 309 248.
      # Check 2: 100 x (4 096 + 512 + 1 024) = 563 200, below the budget.
      table = %{
        "max_topics" => 1_000,
        "max_topic_bytes" => 512,
        "max_payload_bytes" => 4_096,
        "ingest_queue_max" => 100
      }

      assert limits(Map.put(table, "byte_budget", 2_309_248)).byte_budget == 2_309_248

      message = error(Map.put(table, "byte_budget", 2_309_247))
      assert message =~ "max_topics"
      assert message =~ "max_topic_bytes"
      assert message =~ "byte_budget"
    end
  end

  describe "criterion 4b: startup check 2 (ingest bound)" do
    test "ingest_queue_max 1 016 is accepted (1 016 x 264 192 = 268 419 072)" do
      assert limits(%{"ingest_queue_max" => 1_016}).ingest_queue_max == 1_016
    end

    test "ingest_queue_max 1 017 stops with an error that names the three values" do
      message = error(%{"ingest_queue_max" => 1_017})
      assert message =~ "ingest_queue_max"
      assert message =~ "max_packet_bytes"
      assert message =~ "byte_budget"
    end

    test "the bound is exact: ingest_queue_max x max_packet_bytes == byte_budget passes" do
      # max_packet_bytes = 1 024 + 16 + 1 024 = 2 064; 2 064 x 1 000 = 2 064 000.
      table = %{
        "max_topic_bytes" => 16,
        "max_payload_bytes" => 1_024,
        "max_topics" => 1_000,
        "ingest_queue_max" => 1_000
      }

      assert limits(Map.put(table, "byte_budget", 2_064_000)).byte_budget == 2_064_000

      message = error(Map.put(table, "byte_budget", 2_063_999))
      assert message =~ "ingest_queue_max"
    end
  end

  describe "criterion 4c: the defaults pass both checks" do
    test "defaults load with no error and give the spec numbers" do
      result = Limits.load!(%{})
      d = @defaults

      floor =
        d.max_topics * (2 * 640 + 2 * d.max_topic_bytes) +
          (640 + d.max_topic_bytes + d.max_payload_bytes)

      assert floor == 166_663_808
      assert floor <= result.byte_budget
      assert result.ingest_queue_max * result.max_packet_bytes == 264_192_000
      assert result.ingest_queue_max * result.max_packet_bytes <= result.byte_budget
    end
  end

  describe "criterion 6: read_settings! and Config.load! with [limits]" do
    @tag :tmp_dir
    test "a [limits] table in mqtt-lens.toml loads", %{tmp_dir: dir} do
      path = Path.join(dir, "mqtt-lens.toml")

      File.write!(path, """
      [limits]
      max_topics = 10000
      byte_budget = 17179869184
      ingest_queue_max = 5000
      """)

      result = path |> Config.read_settings!() |> Limits.load!()
      assert result.max_topics == 10_000
      assert result.byte_budget == 17_179_869_184
      assert result.ingest_queue_max == 5_000
    end
  end

  describe "criterion 7: no atoms from config input" do
    test "an unknown key does not become an atom" do
      key = "unknown_limit_key_#{System.unique_integer([:positive])}"
      error(%{key => 1})
      assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
    end
  end

  describe "prod runtime.exs" do
    @describetag :tmp_dir

    # ml-afc.3 (test data only): prod config/runtime.exs requires the [oidc]
    # client keys. write_prod_files/2 writes a fake client secret to the temp
    # dir and puts its path in place of @client_secret_file.
    @client_secret_file "<oidc-client-secret-file>"

    @base_toml """
    public_host = "lens.example.org"
    check_origin = ["https://lens.example.org"]

    [oidc]
    issuer = "https://id.example.org/realms/lens"
    client_id = "mqtt-lens"
    client_secret_file = "#{@client_secret_file}"

    [broker]
    host = "broker.example.org"
    username = "mqtt-lens"
    """

    defp write_prod_files(dir, toml) do
      path = Path.join(dir, "mqtt-lens.toml")
      secret_path = Path.join(dir, "oidc_client_secret")
      File.write!(secret_path, "fake-oidc-client-secret-limits-test\n")
      File.write!(path, String.replace(toml, @client_secret_file, secret_path))
      File.write!(Path.join(dir, "secret_key_base"), String.duplicate("k", 80))
      File.write!(Path.join(dir, "signing_salt"), "signing-salt-from-file")
      File.write!(Path.join(dir, "encryption_salt"), "encryption-salt-from-file")
      File.write!(Path.join(dir, "mqtt_password"), "limits-test-password\n")
      path
    end

    defp read_prod_runtime(config_path, secrets_dir) do
      vars = ~w(MQTT_LENS_CONFIG MQTT_LENS_SECRETS_DIR PHX_SERVER)
      saved = Map.new(vars, &{&1, System.get_env(&1)})

      try do
        System.delete_env("PHX_SERVER")
        System.put_env("MQTT_LENS_CONFIG", config_path)
        System.put_env("MQTT_LENS_SECRETS_DIR", secrets_dir)
        ConfigReader.read!(@runtime_exs, env: :prod, target: :host)
      after
        Enum.each(saved, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end
    end

    test "puts the limits in :mqtt_lens, :limits", %{tmp_dir: dir} do
      path = write_prod_files(dir, @base_toml <> "\n[limits]\nhistory_per_topic = 20\n")
      config = read_prod_runtime(path, dir)
      result = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:limits)

      assert take(result) ==
               @defaults |> Map.put(:history_per_topic, 20) |> Map.put(:max_packet_bytes, 264_192)
    end

    test "no [limits] puts the defaults in :mqtt_lens, :limits", %{tmp_dir: dir} do
      path = write_prod_files(dir, @base_toml)
      config = read_prod_runtime(path, dir)
      result = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:limits)
      assert take(result) == Map.put(@defaults, :max_packet_bytes, 264_192)
    end

    test "a failed startup check stops startup with Config.Error", %{tmp_dir: dir} do
      path = write_prod_files(dir, @base_toml <> "\n[limits]\ningest_queue_max = 1017\n")
      error = assert_raise Config.Error, fn -> read_prod_runtime(path, dir) end
      assert Exception.message(error) =~ "ingest_queue_max"
    end
  end
end
