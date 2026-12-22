defmodule MqttLens.ConfigTest do
  @moduledoc """
  Fail-closed config validation (ml-1a7.2, criterion 2; ml-1a7.1.8).

  Specs: architecture/deployment.md#configuration-and-secrets, features/sessions.md.

  Contract under test:

    * `MqttLens.Config.load!(settings, secrets_dir)` validates the non-secret
      settings and reads the secrets from files. It returns a map and raises
      `MqttLens.Config.Error` with a clear message on bad config.
    * `settings` is the parsed `mqtt-lens.toml` (string keys):

          %{
            "public_host" => "lens.example.org",
            "check_origin" => ["https://lens.example.org"],
            "oidc" => %{"issuer" => "https://id.example.org/realms/lens"}
          }

    * `secrets_dir` holds one file for each secret: `secret_key_base`,
      `signing_salt`, `encryption_salt`.
    * In prod, `config/runtime.exs` calls the validation, so bad config stops
      startup with `MqttLens.Config.Error`.
    * `trusted_proxies` (ml-afc.11; features/web-security.md, "Request
      limits") is an optional top-level key: a list of CIDR strings, default
      `[]`. `load!/2` returns it as `:trusted_proxies`, a list of
      `{network_address_tuple, prefix_length}` in the same order, for example
      `[{{10, 0, 0, 0}, 8}]`. `config/runtime.exs` puts this list in the app
      env key `:trusted_proxies` (`MqttLens.ConfigTrustedProxiesProdTest`).
      A CIDR is `<address>/<prefix>`: the address is one that
      `:inet.parse_strict_address/1` accepts, the prefix has digits only.
      These stop startup, and the message has the key and the bad entry:
      the prefix 0 (it trusts each client), no prefix, host bits that are not
      0 (`10.0.0.5/8`: probably a typing error, and it trusts too much), and
      an IPv4-mapped IPv6 network (`::ffff:0:0/96` is `0.0.0.0/0` in an other
      form; write the IPv4 CIDR).
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @secret_key_base String.duplicate("k", 64) <> "-secret-key-base-value"
  @signing_salt "signing-salt-from-file"
  @encryption_salt "encryption-salt-from-file"

  @project_root Path.expand("../..", __DIR__)

  defp valid_settings do
    %{
      "public_host" => "lens.example.org",
      "check_origin" => ["https://lens.example.org"],
      "oidc" => %{"issuer" => "https://id.example.org/realms/lens"}
    }
  end

  defp write_secrets(dir, overrides \\ %{}) do
    %{
      "secret_key_base" => @secret_key_base,
      "signing_salt" => @signing_salt,
      "encryption_salt" => @encryption_salt
    }
    |> Map.merge(overrides)
    |> Enum.each(fn
      {_name, :absent} -> :ok
      {name, content} -> File.write!(Path.join(dir, name), content)
    end)

    dir
  end

  defp load_error(settings, secrets_dir) do
    error =
      assert_raise MqttLens.Config.Error, fn ->
        MqttLens.Config.load!(settings, secrets_dir)
      end

    Exception.message(error)
  end

  describe "valid config" do
    test "returns the secrets read from the secret files", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)

      assert %{
               secret_key_base: @secret_key_base,
               signing_salt: @signing_salt,
               encryption_salt: @encryption_salt,
               check_origin: ["https://lens.example.org"]
             } = MqttLens.Config.load!(valid_settings(), secrets_dir)
    end

    test "accepts an exact https origin with a port", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)
      settings = %{valid_settings() | "check_origin" => ["https://lens.example.org:8443"]}

      assert %{check_origin: ["https://lens.example.org:8443"]} =
               MqttLens.Config.load!(settings, secrets_dir)
    end
  end

  describe "missing secret stops startup" do
    for name <- ~w(secret_key_base signing_salt encryption_salt) do
      @name name

      test "when the #{name} file is absent", %{tmp_dir: dir} do
        secrets_dir = write_secrets(dir, %{@name => :absent})

        assert load_error(valid_settings(), secrets_dir) =~ @name
      end

      test "when the #{name} file is empty", %{tmp_dir: dir} do
        secrets_dir = write_secrets(dir, %{@name => ""})

        assert load_error(valid_settings(), secrets_dir) =~ @name
      end
    end

    test "when the secrets directory does not exist", %{tmp_dir: dir} do
      message = load_error(valid_settings(), Path.join(dir, "no-such-dir"))

      assert message =~ ~r/secret/i
    end

    test "when secret_key_base is shorter than 64 bytes, without the value in the message",
         %{tmp_dir: dir} do
      short = "short-secret-value-0123456789"
      secrets_dir = write_secrets(dir, %{"secret_key_base" => short})

      message = load_error(valid_settings(), secrets_dir)

      assert message =~ "secret_key_base"
      refute message =~ short
    end
  end

  describe "OIDC issuer" do
    test "an http:// issuer stops startup", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)
      settings = put_in(valid_settings(), ["oidc", "issuer"], "http://id.example.org/realms/lens")

      message = load_error(settings, secrets_dir)

      assert message =~ "issuer"
      assert message =~ "https"
    end

    test "an issuer with no scheme stops startup", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)
      settings = put_in(valid_settings(), ["oidc", "issuer"], "id.example.org/realms/lens")

      assert load_error(settings, secrets_dir) =~ "issuer"
    end

    test "an https:// issuer with no host stops startup", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)
      settings = put_in(valid_settings(), ["oidc", "issuer"], "https://")

      assert load_error(settings, secrets_dir) =~ "issuer"
    end

    test "a missing issuer stops startup", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)
      settings = %{valid_settings() | "oidc" => %{}}

      assert load_error(settings, secrets_dir) =~ "issuer"
    end
  end

  describe "check_origin that is not an exact https:// origin stops startup" do
    for {label, value} <- [
          {"http scheme", ["http://lens.example.org"]},
          {"wildcard host", ["https://*.example.org"]},
          {"scheme-less origin", ["//lens.example.org"]},
          {"bare host", ["lens.example.org"]},
          {"origin with a path", ["https://lens.example.org/live"]},
          {"one bad origin among good ones",
           ["https://lens.example.org", "http://lens.example.org"]},
          {"empty list", []},
          {"false", false}
        ] do
      @value value

      test label, %{tmp_dir: dir} do
        secrets_dir = write_secrets(dir)
        settings = %{valid_settings() | "check_origin" => @value}

        assert load_error(settings, secrets_dir) =~ "check_origin"
      end
    end
  end

  describe "unknown or missing keys" do
    test "an unknown top-level key stops startup", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)
      settings = Map.put(valid_settings(), "debug_mode", true)

      message = load_error(settings, secrets_dir)

      assert message =~ "debug_mode"
      assert message =~ ~r/unknown/i
    end

    test "an unknown key in the oidc section stops startup", %{tmp_dir: dir} do
      secrets_dir = write_secrets(dir)
      settings = put_in(valid_settings(), ["oidc", "client_sekret"], "x")

      message = load_error(settings, secrets_dir)

      assert message =~ "client_sekret"
      assert message =~ ~r/unknown/i
    end

    for key <- ~w(public_host check_origin oidc) do
      @key key

      test "a missing #{key} stops startup", %{tmp_dir: dir} do
        secrets_dir = write_secrets(dir)
        settings = Map.delete(valid_settings(), @key)

        assert load_error(settings, secrets_dir) =~ @key
      end
    end
  end

  describe "trusted_proxies (ml-afc.11)" do
    defp load_proxies(value, dir) do
      valid_settings()
      |> Map.put("trusted_proxies", value)
      |> MqttLens.Config.load!(write_secrets(dir))
      |> Map.fetch!(:trusted_proxies)
    end

    test "the default is []: no proxy is trusted", %{tmp_dir: dir} do
      config = MqttLens.Config.load!(valid_settings(), write_secrets(dir))
      assert Map.fetch!(config, :trusted_proxies) == []
    end

    test "an empty list is valid", %{tmp_dir: dir} do
      assert load_proxies([], dir) == []
    end

    test "IPv4 and IPv6 CIDRs are parsed in order", %{tmp_dir: dir} do
      assert load_proxies(
               ["10.0.0.0/8", "192.0.2.7/32", "172.16.0.0/12", "fd00::/8", "2001:db8::5/128"],
               dir
             ) == [
               {{10, 0, 0, 0}, 8},
               {{192, 0, 2, 7}, 32},
               {{172, 16, 0, 0}, 12},
               {{0xFD00, 0, 0, 0, 0, 0, 0, 0}, 8},
               {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 5}, 128}
             ]
    end

    for {label, value} <- [
          {"a string", "10.0.0.0/8"},
          {"null", nil},
          {"a boolean", true},
          {"a number", 8},
          {"a table", %{"cidr" => "10.0.0.0/8"}}
        ] do
      @value value

      test "#{label} is not a list and stops startup", %{tmp_dir: dir} do
        settings = Map.put(valid_settings(), "trusted_proxies", @value)
        message = load_error(settings, write_secrets(dir))
        assert message =~ "trusted_proxies"
        refute message =~ ~r/unknown/i
      end
    end

    for {label, entry} <- [
          {"all IPv4 addresses", "0.0.0.0/0"},
          {"all IPv6 addresses", "::/0"},
          {"prefix 0 with an other address", "10.0.0.0/0"},
          {"prefix 0 with two digits", "0.0.0.0/00"},
          {"all IPv4 addresses in the mapped form", "::ffff:0:0/96"},
          {"an IPv4 network in the mapped form", "::ffff:10.0.0.0/104"},
          {"IPv4 prefix too long", "10.0.0.0/33"},
          {"IPv6 prefix too long", "fd00::/129"},
          {"negative prefix", "10.0.0.0/-1"},
          {"prefix with a sign", "10.0.0.0/+8"},
          {"prefix that is not a number", "10.0.0.0/x"},
          {"netmask", "10.0.0.0/255.0.0.0"},
          {"empty prefix", "10.0.0.0/"},
          {"two prefixes", "10.0.0.0/8/8"},
          {"no prefix", "10.0.0.5"},
          {"no address", "/8"},
          {"empty string", ""},
          {"text", "not-an-ip"},
          {"host name", "proxy.example.org/32"},
          {"wildcard", "*"},
          {"byte above 255", "10.0.256.0/24"},
          {"short IPv4 form", "10.0/16"},
          {"octal IPv4 form", "010.0.0.0/8"},
          {"space before", " 10.0.0.0/8"},
          {"space after", "10.0.0.0/8 "},
          {"line feed after", "10.0.0.0/8\n"},
          {"two CIDRs in one string", "10.0.0.0/8,192.0.2.0/24"},
          {"IPv4 host bits", "10.0.0.5/8"},
          {"IPv6 host bits", "fd00::5/64"},
          {"a number", 10},
          {"a boolean", true},
          {"a list", ["10.0.0.0/8"]},
          {"null", nil}
        ] do
      @entry entry

      test "the bad entry #{inspect(entry)} (#{label}) stops startup", %{tmp_dir: dir} do
        # A good entry before and after it does not hide the bad entry.
        settings =
          Map.put(valid_settings(), "trusted_proxies", ["192.0.2.0/24", @entry, "fd00::/8"])

        message = load_error(settings, write_secrets(dir))
        assert message =~ "trusted_proxies"
        assert message =~ inspect(@entry)
        refute message =~ ~r/unknown/i
      end
    end
  end

  describe "startup wiring" do
    test "config/runtime.exs for prod with no config stops with MqttLens.Config.Error" do
      runtime_exs = Path.join(@project_root, "config/runtime.exs")

      assert_raise MqttLens.Config.Error, fn ->
        Config.Reader.read!(runtime_exs, env: :prod, target: :host)
      end
    end

    test "no signing or encryption salt is a literal in lib/ or in prod config" do
      files =
        Path.wildcard(Path.join(@project_root, "lib/**/*.{ex,exs,heex}")) ++
          Enum.map(~w(config/config.exs config/prod.exs config/runtime.exs), fn file ->
            Path.join(@project_root, file)
          end)

      literal_salt = ~r/(\w*salt\w*:\s*"|\w*salt\w*"?\s*=>\s*"|@\w*salt\w*\s+")/

      offenders =
        for file <- files,
            {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            Regex.match?(literal_salt, line),
            do: "#{Path.relative_to(file, @project_root)}:#{number}: #{String.trim(line)}"

      assert offenders == [], "salts must come from secret files:\n" <> Enum.join(offenders, "\n")
    end
  end
end

defmodule MqttLens.ConfigTrustedProxiesProdTest do
  @moduledoc """
  `trusted_proxies` in the prod `config/runtime.exs` (ml-afc.11). The contract
  is in `MqttLens.ConfigTest`.

  Not async: the tests set environment variables.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  @runtime_exs Path.expand("../../config/runtime.exs", __DIR__)

  defp read_prod_runtime(dir, top_line) do
    for {name, value} <- [
          {"secret_key_base", String.duplicate("k", 80)},
          {"signing_salt", "signing-salt-from-file"},
          {"encryption_salt", "encryption-salt-from-file"},
          {"mqtt_password", "fake-mqtt-password"},
          {"oidc_client_secret", "fake-oidc-client-secret"}
        ] do
      File.write!(Path.join(dir, name), value)
    end

    config_path = Path.join(dir, "mqtt-lens.toml")

    File.write!(config_path, """
    public_host = "lens.example.org"
    check_origin = ["https://lens.example.org"]
    #{top_line}

    [oidc]
    issuer = "https://id.example.org/realms/lens"
    client_id = "mqtt-lens"
    client_secret_file = "#{Path.join(dir, "oidc_client_secret")}"

    [broker]
    host = "broker.example.org"
    username = "mqtt-lens"
    """)

    vars = ~w(MQTT_LENS_CONFIG MQTT_LENS_SECRETS_DIR PHX_SERVER)
    saved = Map.new(vars, &{&1, System.get_env(&1)})

    try do
      System.delete_env("PHX_SERVER")
      System.put_env("MQTT_LENS_CONFIG", config_path)
      System.put_env("MQTT_LENS_SECRETS_DIR", dir)
      Config.Reader.read!(@runtime_exs, env: :prod, target: :host)
    after
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end
  end

  defp app_env(config), do: Keyword.fetch!(config, :mqtt_lens)

  test "the parsed list is in the app env key :trusted_proxies", %{tmp_dir: dir} do
    config = read_prod_runtime(dir, ~s(trusted_proxies = ["10.42.0.0/16", "fd00::/8"]))

    assert Keyword.fetch!(app_env(config), :trusted_proxies) ==
             [{{10, 42, 0, 0}, 16}, {{0xFD00, 0, 0, 0, 0, 0, 0, 0}, 8}]
  end

  test "the app env key is [] when the file does not have the key", %{tmp_dir: dir} do
    config = read_prod_runtime(dir, "")
    assert Keyword.fetch!(app_env(config), :trusted_proxies) == []
  end

  test "a CIDR that trusts all clients stops prod startup", %{tmp_dir: dir} do
    error =
      assert_raise MqttLens.Config.Error, fn ->
        read_prod_runtime(dir, ~s(trusted_proxies = ["0.0.0.0/0"]))
      end

    message = Exception.message(error)
    assert message =~ "trusted_proxies"
    refute message =~ ~r/unknown/i
  end
end
