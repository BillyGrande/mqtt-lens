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
      `port`, `tls`, `ca_file`, `anonymous`, `username`, `password`,
      `protocol_version`, `client_id` and `subscribe_roots`.
    * `password` is a 0-arity function that returns the trimmed content of the
      file `mqtt_password` (emqtt accepts a function for `password`). Thus
      neither `inspect/1` nor the Erlang `~p` format shows the password.
    * Defaults: `port` 1883 (8883 with `tls = true`), `tls` false, `ca_file`
      nil, `anonymous` false, `protocol_version` "5.0", `subscribe_roots`
      ["#"], `client_id` "mqtt-lens-" + HOSTNAME (other characters become "-",
      cut to 64 bytes).
    * `anonymous = true` (opt-in, ml-mna.7, decision 0014): `username` must not
      be in the table, and no entry named `mqtt_password` may exist in the
      secrets directory (`File.lstat/1` does not return `{:error, :enoent}`).
      Then `username` and `password` are nil. With `anonymous` absent or false,
      the entry must be a readable regular file (or a symlink to one).
    * `MqttLens.Config.Broker.log_startup_warning/1` logs one fixed
      `INSECURE:` warning with the metadata `event: :broker_anonymous` when
      `anonymous` is true, and nothing when it is false.
    * On any problem it raises `MqttLens.Config.Error` with all errors in one
      message. The message names the bad key. It never contains the password.
    * `MqttLens.Config.load!/2` accepts `broker` and `limits` as top keys.
    * Prod `config/runtime.exs` puts the result in `:mqtt_lens, :broker`. It
      stays fail closed (criterion 6a).

  Not async: some tests set the HOSTNAME env var and the prod runtime env vars.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Config
  alias MqttLens.Config.Broker

  import ExUnit.CaptureLog

  @password "Pw-known-7f3a9c-broker-secret"

  # Known config values for criterion 9f. None of them may be in the warning.
  @log_host "anon-host-x7k2.example.org"
  @log_username "anon-user-q9w3"
  @log_client_id "anon-client-z5v8"
  @log_root "anon-root-m4n6"

  # Metadata that the Logger adds to each entry (not log_startup_warning/1).
  @logger_meta_keys [:time, :pid, :gl, :mfa, :file, :line, :domain, :application]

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

  @anon_broker_toml """
  [broker]
  host = "broker.example.org"
  anonymous = true
  """

  # ml-afc.3 (test data only): prod config/runtime.exs requires the [oidc]
  # client keys. write_prod_files/2 writes a fake client secret to the temp
  # dir and puts its path in place of @client_secret_file. Only for the prod
  # runtime.exs tests; [oidc] stays the last table.
  @client_secret_file "<oidc-client-secret-file>"
  @prod_base_toml @base_toml <>
                    """
                    client_id = "mqtt-lens"
                    client_secret_file = "#{@client_secret_file}"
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
      assert config.anonymous == false
      assert config.username == "mqtt-lens"
      assert config.protocol_version == "5.0"
      assert config.client_id == "mqtt-lens-lens-pod-0"
      assert config.subscribe_roots == ["#"]
      assert is_function(config.password, 0)
      assert config.password.() == @password
    end

    test "anonymous = false is returned as false with username and password",
         %{tmp_dir: dir} do
      config = load(broker(%{"anonymous" => false}), dir)

      assert config.anonymous == false
      assert config.username == "mqtt-lens"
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
            broker(%{"username" => ""}),
            broker(%{"anonymous" => "yes"}),
            anon_broker(),
            anon_broker(%{"username" => "mqtt-lens"})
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
      secret_path = Path.join(dir, "oidc_client_secret")
      File.write!(secret_path, "fake-oidc-client-secret-broker-test\n")
      File.write!(path, String.replace(toml, @client_secret_file, secret_path))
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
      path = write_prod_files(dir, @prod_base_toml <> "\n" <> @broker_toml)
      config = read_prod_runtime(path, write_password(dir))
      broker = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:broker)

      assert broker.host == "broker.example.org"
      assert broker.port == 1883
      assert broker.anonymous == false
      assert broker.username == "mqtt-lens"
      assert broker.password.() == @password
      refute inspect(config) =~ @password
      refute pformat(config) =~ @password
    end

    test "missing [broker] stops startup with Config.Error", %{tmp_dir: dir} do
      path = write_prod_files(dir, @prod_base_toml)

      error =
        assert_raise Config.Error, fn -> read_prod_runtime(path, write_password(dir)) end

      assert Exception.message(error) =~ "broker"
    end

    test "missing mqtt_password stops startup with Config.Error", %{tmp_dir: dir} do
      path = write_prod_files(dir, @prod_base_toml <> "\n" <> @broker_toml)

      error = assert_raise Config.Error, fn -> read_prod_runtime(path, dir) end
      assert Exception.message(error) =~ "mqtt_password"
    end

    # Criterion 6a: prod runtime.exs stays fail closed (anonymous absent or false).
    for {label, extra} <- [
          {"no anonymous key", ""},
          {"anonymous = false", "anonymous = false\n"}
        ],
        {what, content} <- [
          {"a missing", nil},
          {"an empty", ""},
          {"a whitespace-only", " \n\t \r\n"}
        ] do
      @extra extra
      @content content

      test "#{label}: #{what} mqtt_password stops prod startup with Config.Error",
           %{tmp_dir: dir} do
        path = write_prod_files(dir, @prod_base_toml <> "\n" <> @broker_toml <> @extra)
        if @content, do: write_password(dir, @content)

        error = assert_raise Config.Error, fn -> read_prod_runtime(path, dir) end
        assert Exception.message(error) =~ "mqtt_password"
      end
    end

    test "anonymous = false with no username stops prod startup", %{tmp_dir: dir} do
      toml = @prod_base_toml <> "\n[broker]\nhost = \"broker.example.org\"\nanonymous = false\n"
      path = write_prod_files(dir, toml)

      error =
        assert_raise Config.Error, fn -> read_prod_runtime(path, write_password(dir)) end

      assert Exception.message(error) =~ "username"
    end

    # Criterion 9a: the opt-in starts with no username and no mqtt_password.
    test "anonymous = true with no username and no mqtt_password starts", %{tmp_dir: dir} do
      path = write_prod_files(dir, @prod_base_toml <> "\n" <> @anon_broker_toml)
      refute File.exists?(Path.join(dir, "mqtt_password"))

      broker = path |> read_prod_runtime(dir) |> prod_broker()

      assert broker.anonymous == true
      assert broker.username == nil
      assert broker.password == nil
      assert broker.host == "broker.example.org"
      assert broker.port == 1883
    end

    test "anonymous = true with an mqtt_password file stops prod startup", %{tmp_dir: dir} do
      path = write_prod_files(dir, @prod_base_toml <> "\n" <> @anon_broker_toml)

      error =
        assert_raise Config.Error, fn -> read_prod_runtime(path, write_password(dir)) end

      message = Exception.message(error)
      assert message =~ "mqtt_password"
      refute message =~ @password
    end
  end

  describe "criterion 9a: anonymous = true with no username and no mqtt_password loads" do
    test "anonymous true, username nil, password nil, other keys at their defaults",
         %{tmp_dir: dir} do
      config = Broker.load!(anon_broker(), dir)

      assert config.anonymous == true
      assert config.username == nil
      assert config.password == nil
      assert config.host == "broker.example.org"
      assert config.port == 1883
      assert config.tls == false
      assert config.ca_file == nil
      assert config.protocol_version == "5.0"
      assert config.client_id == "mqtt-lens-lens-pod-0"
      assert config.subscribe_roots == ["#"]
    end

    test "a missing secrets directory has no mqtt_password entry", %{tmp_dir: dir} do
      config = Broker.load!(anon_broker(), Path.join(dir, "no-such-dir"))
      assert config.anonymous == true
      assert config.password == nil
    end

    test "the other keys are validated and returned as usual", %{tmp_dir: dir} do
      config =
        Broker.load!(
          anon_broker(%{
            "tls" => true,
            "protocol_version" => "3.1.1",
            "client_id" => "anon-Client_01",
            "subscribe_roots" => ["telemetry/#"]
          }),
          dir
        )

      assert config.port == 8883
      assert config.tls == true
      assert config.protocol_version == "3.1.1"
      assert config.client_id == "anon-Client_01"
      assert config.subscribe_roots == ["telemetry/#"]
    end

    test "a bad other key still stops", %{tmp_dir: dir} do
      assert load_error(anon_broker(%{"port" => 0}), dir) =~ "port"
    end
  end

  describe "criterion 9b: anonymous = true with username stops" do
    test "the error names username", %{tmp_dir: dir} do
      assert load_error(anon_broker(%{"username" => "mqtt-lens"}), dir) =~ "username"
    end

    test "username and an mqtt_password file are both named in one message",
         %{tmp_dir: dir} do
      message = load_error(anon_broker(%{"username" => "mqtt-lens"}), write_password(dir))
      assert message =~ "username"
      assert message =~ "mqtt_password"
    end
  end

  describe "criterion 9c: anonymous = true with an mqtt_password entry stops" do
    test "a non-empty file; the message does not contain the content", %{tmp_dir: dir} do
      message = load_error(anon_broker(), write_password(dir))
      assert message =~ "mqtt_password"
      refute message =~ @password
    end

    test "an empty file", %{tmp_dir: dir} do
      assert load_error(anon_broker(), write_password(dir, "")) =~ "mqtt_password"
    end

    test "a whitespace-only file", %{tmp_dir: dir} do
      assert load_error(anon_broker(), write_password(dir, " \n")) =~ "mqtt_password"
    end

    test "a directory", %{tmp_dir: dir} do
      File.mkdir!(Path.join(dir, "mqtt_password"))
      assert load_error(anon_broker(), dir) =~ "mqtt_password"
    end

    test "a broken symlink", %{tmp_dir: dir} do
      File.ln_s!(Path.join(dir, "no-such-target"), Path.join(dir, "mqtt_password"))
      assert load_error(anon_broker(), dir) =~ "mqtt_password"
    end

    test "a file that the app cannot read; the message does not contain the content",
         %{tmp_dir: dir} do
      unreadable_password(dir)
      message = load_error(anon_broker(), dir)
      assert message =~ "mqtt_password"
      refute message =~ @password
    end
  end

  describe "criterion 9d: anonymous that is not a boolean stops" do
    for value <- ["true", 1, "yes"] do
      @value value

      test "anonymous = #{inspect(value)} names anonymous", %{tmp_dir: dir} do
        assert error(broker(%{"anonymous" => @value}), dir) =~ "anonymous"
      end
    end

    test "a non-boolean anonymous does not become an atom", %{tmp_dir: dir} do
      value = "anon_#{System.unique_integer([:positive])}"
      error(broker(%{"anonymous" => value}), dir)
      assert_raise ArgumentError, fn -> String.to_existing_atom(value) end
    end
  end

  # Criteria 2, 9e and 9g: with anonymous absent or false, username and a
  # readable regular mqtt_password file are required (fail closed).
  for {mode, extra} <- [
        {"no anonymous key", %{}},
        {"anonymous = false", %{"anonymous" => false}}
      ] do
    describe "criteria 2, 9e and 9g (#{mode}): fail closed" do
      @extra extra

      test "missing username stops", %{tmp_dir: dir} do
        settings = %{"broker" => Map.merge(%{"host" => "broker.example.org"}, @extra)}
        assert error(settings, dir) =~ "username"
      end

      test "a missing mqtt_password stops", %{tmp_dir: dir} do
        assert load_error(broker(@extra), dir) =~ "mqtt_password"
      end

      test "an empty mqtt_password stops", %{tmp_dir: dir} do
        assert load_error(broker(@extra), write_password(dir, "")) =~ "mqtt_password"
      end

      test "a whitespace-only mqtt_password stops", %{tmp_dir: dir} do
        assert load_error(broker(@extra), write_password(dir, " \n\t \r\n")) =~
                 "mqtt_password"
      end

      test "an mqtt_password that is a directory stops", %{tmp_dir: dir} do
        File.mkdir!(Path.join(dir, "mqtt_password"))
        assert load_error(broker(@extra), dir) =~ "mqtt_password"
      end

      test "an mqtt_password that is a broken symlink stops", %{tmp_dir: dir} do
        File.ln_s!(Path.join(dir, "no-such-target"), Path.join(dir, "mqtt_password"))
        assert load_error(broker(@extra), dir) =~ "mqtt_password"
      end

      test "an mqtt_password file that the app cannot read stops", %{tmp_dir: dir} do
        unreadable_password(dir)
        assert load_error(broker(@extra), dir) =~ "mqtt_password"
      end

      test "an mqtt_password symlink to a readable regular file is accepted",
           %{tmp_dir: dir} do
        target = Path.join(dir, "real_password")
        File.write!(target, @password <> "\n")
        File.ln_s!(target, Path.join(dir, "mqtt_password"))

        config = Broker.load!(broker(@extra), dir)
        assert config.anonymous == false
        assert config.password.() == @password
      end
    end
  end

  describe "criterion 9f: log_startup_warning/1" do
    setup :attach_log_probe

    test "anonymous true logs one fixed :warning with no config value in text or metadata",
         %{tmp_dir: dir} do
      config =
        anon_broker(%{
          "host" => @log_host,
          "client_id" => @log_client_id,
          "subscribe_roots" => [@log_root <> "/#"]
        })
        |> Broker.load!(dir)
        |> Map.put(:username, @log_username)
        |> Map.put(:password, fn -> @password end)

      log = capture_log(fn -> Broker.log_startup_warning(config) end)

      assert [event] = probe_events()
      assert event.level == :warning

      text = event_text(event)
      assert String.starts_with?(text, "INSECURE:")
      assert text =~ "T19"
      assert log =~ "INSECURE:"

      assert event.meta[:event] == :broker_anonymous

      added = event.meta |> Map.keys() |> Kernel.--(@logger_meta_keys) |> Enum.sort()
      assert added == [:event]

      values = Enum.map(event.meta, fn {_key, value} -> inspect(value, limit: :infinity) end)

      for forbidden <- [@password, @log_host, @log_username, @log_client_id, @log_root] do
        refute text =~ forbidden
        refute log =~ forbidden
        for value <- values, do: refute(value =~ forbidden)
      end
    end

    test "the text is fixed: two configs give the same text", %{tmp_dir: dir} do
      first = Broker.load!(anon_broker(%{"host" => "a.example.org"}), dir)

      second =
        Broker.load!(
          anon_broker(%{"host" => "10.1.2.3", "client_id" => "other-id", "port" => 1884}),
          dir
        )

      capture_log(fn ->
        Broker.log_startup_warning(first)
        Broker.log_startup_warning(second)
      end)

      assert [one, two] = probe_events()
      assert event_text(one) == event_text(two)
    end

    test "anonymous false logs nothing", %{tmp_dir: dir} do
      config = load(broker(), dir)
      capture_log(fn -> Broker.log_startup_warning(config) end)
      assert probe_events() == []
    end

    test "load!/2 logs nothing (anonymous true and false)", %{tmp_dir: dir} do
      anon_dir = Path.join(dir, "anon")
      File.mkdir!(anon_dir)

      capture_log(fn ->
        Broker.load!(anon_broker(), anon_dir)
        load(broker(), dir)
      end)

      assert probe_events() == []
    end
  end

  # Helpers for the anonymous opt-in and the log probe.

  defp anon_broker(overrides \\ %{}) do
    %{
      "broker" => Map.merge(%{"host" => "broker.example.org", "anonymous" => true}, overrides)
    }
  end

  defp unreadable_password(dir) do
    path = Path.join(dir, "mqtt_password")
    File.write!(path, @password <> "\n")
    File.chmod!(path, 0o000)
    # The test is only valid when the file is really unreadable (not root).
    assert {:error, :eacces} = File.read(path)
    path
  end

  defp prod_broker(config), do: config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:broker)

  defp attach_log_probe(_context) do
    # A fixed handler id: the module is not async, so one probe at a time.
    id = :mqtt_lens_broker_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
    :ok
  end

  # The log events of this test process only.
  defp probe_events(acc \\ []) do
    me = self()

    receive do
      {:log_probe, %{meta: %{pid: ^me}} = event} -> probe_events([event | acc])
      {:log_probe, _other} -> probe_events(acc)
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)

  defp event_text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  defp event_text(%{msg: {format, args}}),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()
end

defmodule MqttLens.ConfigBrokerTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
