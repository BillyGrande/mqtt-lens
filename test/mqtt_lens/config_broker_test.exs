defmodule MqttLens.ConfigBrokerTest do
  @moduledoc """
  The `[broker]` table of `mqtt-lens.toml` and the `mqtt_password` secret (ml-mna.2).

  Specs: features/broker-ingest.md#configuration-broker-table,
  architecture/deployment.md#configuration-and-secrets,
  architecture/supervision-tree.md (Crash reports).

  Contract under test:

    * `MqttLens.Config.Broker.load!(settings, secrets_dir)` takes the full
      parsed settings (string keys, the `"broker"` key holds the table) and the
      secrets directory. It returns a map or struct with the atom keys `host`,
      `port`, `tls`, `ca_file`, `username`, `password`, `protocol_version`,
      `client_id` and `subscribe_roots`.
    * `password` is a 0-arity function that returns the trimmed content of the
      file `mqtt_password` (emqtt accepts a function for `password`). Thus
      neither `inspect/1` nor the Erlang `~p` format shows the password.
    * Defaults: `port` 1883 (8883 with `tls = true`), `tls` false, `ca_file`
      nil, `protocol_version` "5.0", `subscribe_roots` ["#"], `client_id`
      "mqtt-lens-" + HOSTNAME (other characters become "-", cut to 64 bytes).
    * On any problem it raises `MqttLens.Config.Error` with all errors in one
      message. The message names the bad key. It never contains the password.
    * `MqttLens.Config.load!/2` accepts `broker` and `limits` as top keys.
    * Prod `config/runtime.exs` puts the result in `:mqtt_lens, :broker`.

  Not async: some tests set the HOSTNAME env var and the prod runtime env vars.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Config
  alias MqttLens.Config.Broker

  @password "Pw-known-7f3a9c-broker-secret"

  @project_root Path.expand("../..", __DIR__)
  @runtime_exs Path.join(@project_root, "config/runtime.exs")
  @image_fixtures Path.join(@project_root, "test/support/image")

  @secret_key_base String.duplicate("k", 64) <> "-secret-key-base-value"

  @base_toml """
  public_host = "lens.example.org"
  check_origin = ["https://lens.example.org"]

  [oidc]
  issuer = "https://id.example.org/realms/lens"
  """

  @broker_toml """
  [broker]
  host = "broker.example.org"
  username = "mqtt-lens"
  """

  setup do
    saved = System.get_env("HOSTNAME")

    on_exit(fn ->
      if saved, do: System.put_env("HOSTNAME", saved), else: System.delete_env("HOSTNAME")
    end)

    System.put_env("HOSTNAME", "lens-pod-0")
    :ok
  end

  defp broker(overrides \\ %{}) do
    %{
      "broker" =>
        Map.merge(%{"host" => "broker.example.org", "username" => "mqtt-lens"}, overrides)
    }
  end

  defp write_password(dir, content \\ @password <> "\n") do
    File.write!(Path.join(dir, "mqtt_password"), content)
    dir
  end

  defp load(settings, dir), do: Broker.load!(settings, write_password(dir))

  defp load_error(settings, secrets_dir) do
    error = assert_raise Config.Error, fn -> Broker.load!(settings, secrets_dir) end
    message = Exception.message(error)
    refute message =~ @password
    message
  end

  defp error(settings, dir), do: load_error(settings, write_password(dir))

  defp pformat(term), do: :io_lib.format(~c"~p", [term]) |> IO.iodata_to_binary()

  describe "criterion 1: values and defaults" do
    test "a minimal table gives the spec defaults", %{tmp_dir: dir} do
      config = load(broker(), dir)

      assert config.host == "broker.example.org"
      assert config.port == 1883
      assert config.tls == false
      assert config.ca_file == nil
      assert config.username == "mqtt-lens"
      assert config.protocol_version == "5.0"
      assert config.client_id == "mqtt-lens-lens-pod-0"
      assert config.subscribe_roots == ["#"]
      assert is_function(config.password, 0)
      assert config.password.() == @password
    end

    test "tls = true gives the default port 8883", %{tmp_dir: dir} do
      config = load(broker(%{"tls" => true}), dir)
      assert config.tls == true
      assert config.port == 8883
    end

    test "all keys set are returned as given", %{tmp_dir: dir} do
      ca_file = Path.join(dir, "ca.pem")
      File.write!(ca_file, "not a real certificate\n")

      config =
        load(
          broker(%{
            "host" => "10.0.0.5",
            "port" => 8884,
            "tls" => true,
            "ca_file" => ca_file,
            "protocol_version" => "3.1.1",
            "client_id" => "lens_Client-01",
            "subscribe_roots" => ["telemetry/#", "$SYS/#", "events/+/state"]
          }),
          dir
        )

      assert config.host == "10.0.0.5"
      assert config.port == 8884
      assert config.tls == true
      assert config.ca_file == ca_file
      assert config.protocol_version == "3.1.1"
      assert config.client_id == "lens_Client-01"
      assert config.subscribe_roots == ["telemetry/#", "$SYS/#", "events/+/state"]
    end

    test "port 1 and port 65535 are accepted", %{tmp_dir: dir} do
      assert load(broker(%{"port" => 1}), dir).port == 1
      assert load(broker(%{"port" => 65_535}), dir).port == 65_535
    end

    test "tls = false with no port gives 1883", %{tmp_dir: dir} do
      assert load(broker(%{"tls" => false}), dir).port == 1883
    end

    test "client_id of exactly 64 bytes is accepted", %{tmp_dir: dir} do
      id = String.duplicate("a", 64)
      assert load(broker(%{"client_id" => id}), dir).client_id == id
    end

    test "32 subscribe_roots are accepted", %{tmp_dir: dir} do
      roots = for n <- 1..32, do: "root#{n}/#"
      assert load(broker(%{"subscribe_roots" => roots}), dir).subscribe_roots == roots
    end

    test "username of 256 bytes is accepted", %{tmp_dir: dir} do
      name = String.duplicate("u", 256)
      assert load(broker(%{"username" => name}), dir).username == name
    end

    test "the password is the file content with outer whitespace trimmed", %{tmp_dir: dir} do
      write_password(dir, "  " <> @password <> " \r\n")
      assert Broker.load!(broker(), dir).password.() == @password
    end
  end

  describe "criterion 2: fail closed" do
    test "missing [broker] stops", %{tmp_dir: dir} do
      assert error(%{}, dir) =~ "broker"
    end

    test "[broker] that is not a table stops", %{tmp_dir: dir} do
      assert error(%{"broker" => "broker.example.org"}, dir) =~ "broker"
    end

    test "missing host stops", %{tmp_dir: dir} do
      settings = %{"broker" => %{"username" => "mqtt-lens"}}
      assert error(settings, dir) =~ "host"
    end

    test "a host that is not a host name or IPv4 address stops", %{tmp_dir: dir} do
      assert error(broker(%{"host" => "bad host"}), dir) =~ "host"
      assert error(broker(%{"host" => "mqtt://broker.example.org"}), dir) =~ "host"
      assert error(broker(%{"host" => 5}), dir) =~ "host"
    end

    test "missing username stops", %{tmp_dir: dir} do
      settings = %{"broker" => %{"host" => "broker.example.org"}}
      assert error(settings, dir) =~ "username"
    end

    test "an empty, too long or control-character username stops", %{tmp_dir: dir} do
      assert error(broker(%{"username" => ""}), dir) =~ "username"
      assert error(broker(%{"username" => String.duplicate("u", 257)}), dir) =~ "username"
      assert error(broker(%{"username" => "mqtt\nlens"}), dir) =~ "username"
      assert error(broker(%{"username" => <<0xFF, 0xFE>>}), dir) =~ "username"
    end

    test "an unknown key in [broker] stops", %{tmp_dir: dir} do
      assert error(broker(%{"keepalive" => 60}), dir) =~ "keepalive"
    end

    test "a password key in [broker] stops and its value is not in the message",
         %{tmp_dir: dir} do
      message = error(broker(%{"password" => @password}), dir)
      assert message =~ "password"
      refute message =~ @password
    end

    test "port 0 stops", %{tmp_dir: dir} do
      assert error(broker(%{"port" => 0}), dir) =~ "port"
    end

    test "port 65536 stops", %{tmp_dir: dir} do
      assert error(broker(%{"port" => 65_536}), dir) =~ "port"
    end

    test "a port that is not an integer stops", %{tmp_dir: dir} do
      assert error(broker(%{"port" => "1883"}), dir) =~ "port"
      assert error(broker(%{"port" => 1883.0}), dir) =~ "port"
    end

    test "tls that is not a boolean stops", %{tmp_dir: dir} do
      assert error(broker(%{"tls" => "true"}), dir) =~ "tls"
      assert error(broker(%{"tls" => 1}), dir) =~ "tls"
    end

    test "ca_file with tls = false stops", %{tmp_dir: dir} do
      ca_file = Path.join(dir, "ca.pem")
      File.write!(ca_file, "not a real certificate\n")
      assert error(broker(%{"tls" => false, "ca_file" => ca_file}), dir) =~ "ca_file"
    end

    test "ca_file with no tls key (default false) stops", %{tmp_dir: dir} do
      ca_file = Path.join(dir, "ca.pem")
      File.write!(ca_file, "not a real certificate\n")
      assert error(broker(%{"ca_file" => ca_file}), dir) =~ "ca_file"
    end

    test "protocol_version 5 (integer) stops", %{tmp_dir: dir} do
      assert error(broker(%{"protocol_version" => 5}), dir) =~ "protocol_version"
    end

    test "protocol_version \"4.0\" stops", %{tmp_dir: dir} do
      assert error(broker(%{"protocol_version" => "4.0"}), dir) =~ "protocol_version"
    end

    test "client_id with a character outside A-Z a-z 0-9 _ - stops", %{tmp_dir: dir} do
      assert error(broker(%{"client_id" => "mqtt.lens"}), dir) =~ "client_id"
      assert error(broker(%{"client_id" => "mqtt lens"}), dir) =~ "client_id"
      assert error(broker(%{"client_id" => "mqtt/lens"}), dir) =~ "client_id"
    end

    test "client_id longer than 64 bytes stops", %{tmp_dir: dir} do
      assert error(broker(%{"client_id" => String.duplicate("a", 65)}), dir) =~ "client_id"
    end

    test "empty client_id stops", %{tmp_dir: dir} do
      assert error(broker(%{"client_id" => ""}), dir) =~ "client_id"
    end

    test "empty subscribe_roots stops", %{tmp_dir: dir} do
      assert error(broker(%{"subscribe_roots" => []}), dir) =~ "subscribe_roots"
    end

    test "more than 32 subscribe_roots stops", %{tmp_dir: dir} do
      roots = for n <- 1..33, do: "root#{n}/#"
      assert error(broker(%{"subscribe_roots" => roots}), dir) =~ "subscribe_roots"
    end

    test "a duplicate in subscribe_roots stops", %{tmp_dir: dir} do
      roots = ["a/#", "b/#", "a/#"]
      assert error(broker(%{"subscribe_roots" => roots}), dir) =~ "subscribe_roots"
    end

    test "an invalid filter in subscribe_roots stops", %{tmp_dir: dir} do
      message = error(broker(%{"subscribe_roots" => ["ok/#", "a/#/b"]}), dir)
      assert message =~ "subscribe_roots"
      assert message =~ "a/#/b"
    end

    test "subscribe_roots that is not a list of strings stops", %{tmp_dir: dir} do
      assert error(broker(%{"subscribe_roots" => "#"}), dir) =~ "subscribe_roots"
      assert error(broker(%{"subscribe_roots" => [1]}), dir) =~ "subscribe_roots"
    end

    test "a missing mqtt_password file stops", %{tmp_dir: dir} do
      assert load_error(broker(), dir) =~ "mqtt_password"
    end

    test "an empty mqtt_password file stops", %{tmp_dir: dir} do
      write_password(dir, "")
      assert load_error(broker(), dir) =~ "mqtt_password"
    end

    test "a whitespace-only mqtt_password file stops", %{tmp_dir: dir} do
      write_password(dir, " \n\t \r\n")
      assert load_error(broker(), dir) =~ "mqtt_password"
    end

    test "a missing secrets directory stops", %{tmp_dir: dir} do
      assert load_error(broker(), Path.join(dir, "no-such-dir")) =~ "mqtt_password"
    end

    test "all errors are in one message", %{tmp_dir: dir} do
      message = error(broker(%{"port" => 0, "tls" => "yes", "client_id" => "a.b"}), dir)
      assert message =~ "port"
      assert message =~ "tls"
      assert message =~ "client_id"
    end

    test "bad config and a missing password are both in one message", %{tmp_dir: dir} do
      message = load_error(broker(%{"port" => 0}), dir)
      assert message =~ "port"
      assert message =~ "mqtt_password"
    end
  end

  describe "criterion 3: default client_id from HOSTNAME" do
    test "dots and other characters become -", %{tmp_dir: dir} do
      System.put_env("HOSTNAME", "pod.example.local")
      assert load(broker(), dir).client_id == "mqtt-lens-pod-example-local"

      System.put_env("HOSTNAME", "lens_pod:1 a")
      assert load(broker(), dir).client_id == "mqtt-lens-lens_pod-1-a"
    end

    test "a long host name is cut to 64 bytes", %{tmp_dir: dir} do
      System.put_env("HOSTNAME", String.duplicate("h", 100) <> ".svc")
      client_id = load(broker(), dir).client_id

      assert byte_size(client_id) == 64
      assert client_id == "mqtt-lens-" <> String.duplicate("h", 54)
    end

    test "with no HOSTNAME the host name of the machine is used", %{tmp_dir: dir} do
      System.delete_env("HOSTNAME")
      {:ok, host} = :inet.gethostname()

      full = "mqtt-lens-" <> String.replace(to_string(host), ~r/[^A-Za-z0-9_-]/, "-")
      expected = binary_part(full, 0, min(64, byte_size(full)))

      client_id = load(broker(), dir).client_id
      assert client_id == expected
      assert client_id =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/
    end

    test "a client_id in the table is used, not HOSTNAME", %{tmp_dir: dir} do
      System.put_env("HOSTNAME", "pod.example.local")
      assert load(broker(%{"client_id" => "fixed-id"}), dir).client_id == "fixed-id"
    end
  end

  describe "criterion 5: the password is never shown" do
    test "inspect/1 of the broker config does not show the password", %{tmp_dir: dir} do
      config = load(broker(), dir)

      refute inspect(config) =~ @password
      refute inspect(config, limit: :infinity, printable_limit: :infinity) =~ @password
      refute inspect(config, structs: false, limit: :infinity) =~ @password
    end

    test "the Erlang ~p format of the broker config does not show the password",
         %{tmp_dir: dir} do
      config = load(broker(), dir)

      refute pformat(config) =~ @password
      refute pformat({:child_start_args, [config]}) =~ @password
    end

    test "the password function returns the exact text", %{tmp_dir: dir} do
      config = load(broker(), dir)
      assert config.password.() === @password
    end

    test "no Config.Error message of the module contains the password", %{tmp_dir: dir} do
      write_password(dir)

      for settings <- [
            %{},
            %{"broker" => 1},
            broker(%{"port" => 0}),
            broker(%{"tls" => "yes", "ca_file" => "/x.pem"}),
            broker(%{"client_id" => "a.b", "subscribe_roots" => ["a/#/b"]}),
            broker(%{"password" => @password}),
            broker(%{"username" => ""})
          ] do
        load_error(settings, dir)
      end
    end
  end

  describe "criterion 6: MqttLens.Config.load!/2 accepts broker and limits tables" do
    test "settings with [broker] and [limits] tables load", %{tmp_dir: dir} do
      write_password(dir)
      File.write!(Path.join(dir, "secret_key_base"), @secret_key_base)
      File.write!(Path.join(dir, "signing_salt"), "signing-salt-from-file")
      File.write!(Path.join(dir, "encryption_salt"), "encryption-salt-from-file")

      settings =
        Map.merge(
          %{
            "public_host" => "lens.example.org",
            "check_origin" => ["https://lens.example.org"],
            "oidc" => %{"issuer" => "https://id.example.org/realms/lens"},
            "limits" => %{"max_topics" => 10_000}
          },
          broker()
        )

      assert %{public_host: "lens.example.org"} = Config.load!(settings, dir)
    end

    test "read_settings! reads [broker] and [limits] for Broker.load!", %{tmp_dir: dir} do
      path = Path.join(dir, "mqtt-lens.toml")

      File.write!(path, """
      #{@base_toml}
      [broker]
      host = "broker.example.org"
      port = 8883
      tls = true
      username = "mqtt-lens"
      protocol_version = "3.1.1"
      subscribe_roots = ["telemetry/#", "$SYS/#"]

      [limits]
      max_topics = 10000
      """)

      settings = Config.read_settings!(path)
      config = load(settings, dir)

      assert config.port == 8883
      assert config.tls == true
      assert config.protocol_version == "3.1.1"
      assert config.subscribe_roots == ["telemetry/#", "$SYS/#"]
    end
  end

  describe "criterion 7: no atoms from config input" do
    test "an unknown key does not become an atom", %{tmp_dir: dir} do
      key = "unknown_broker_key_#{System.unique_integer([:positive])}"
      error(broker(%{key => 1}), dir)
      assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
    end

    test "a bad protocol_version does not become an atom", %{tmp_dir: dir} do
      value = "9.#{System.unique_integer([:positive])}"
      error(broker(%{"protocol_version" => value}), dir)
      assert_raise ArgumentError, fn -> String.to_existing_atom(value) end
    end
  end

  describe "image fixture" do
    test "the image fixture has a valid [broker] table and mqtt_password" do
      settings = Config.read_settings!(Path.join(@image_fixtures, "mqtt-lens.toml"))
      config = Broker.load!(settings, Path.join(@image_fixtures, "secrets"))

      assert is_binary(config.host)
      assert config.password.() != ""
    end
  end

  describe "prod runtime.exs" do
    defp write_prod_files(dir, toml) do
      path = Path.join(dir, "mqtt-lens.toml")
      File.write!(path, toml)
      File.write!(Path.join(dir, "secret_key_base"), @secret_key_base)
      File.write!(Path.join(dir, "signing_salt"), "signing-salt-from-file")
      File.write!(Path.join(dir, "encryption_salt"), "encryption-salt-from-file")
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

    test "puts the broker config in :mqtt_lens, :broker", %{tmp_dir: dir} do
      path = write_prod_files(dir, @base_toml <> "\n" <> @broker_toml)
      config = read_prod_runtime(path, write_password(dir))
      broker = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:broker)

      assert broker.host == "broker.example.org"
      assert broker.port == 1883
      assert broker.username == "mqtt-lens"
      assert broker.password.() == @password
      refute inspect(config) =~ @password
      refute pformat(config) =~ @password
    end

    test "missing [broker] stops startup with Config.Error", %{tmp_dir: dir} do
      path = write_prod_files(dir, @base_toml)

      error =
        assert_raise Config.Error, fn -> read_prod_runtime(path, write_password(dir)) end

      assert Exception.message(error) =~ "broker"
    end

    test "missing mqtt_password stops startup with Config.Error", %{tmp_dir: dir} do
      path = write_prod_files(dir, @base_toml <> "\n" <> @broker_toml)

      error = assert_raise Config.Error, fn -> read_prod_runtime(path, dir) end
      assert Exception.message(error) =~ "mqtt_password"
    end
  end
end
