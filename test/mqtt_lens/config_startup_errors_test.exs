defmodule MqttLens.ConfigStartupErrorsTest do
  @moduledoc """
  Startup errors of prod `config/runtime.exs` (ml-mna.10: ml-mna.2.3, .2.4, .2.5, .2.6).

  Specs: architecture/deployment.md "Configuration and secrets",
  features/broker-ingest.md "Configuration (`[broker]` table)",
  architecture/resource-safety.md (limits table).

  Contract under test:

    * Criterion 3: a settings file or a secret file that is a FIFO, a device or larger than
      1 MiB stops startup with `MqttLens.Config.Error`, with no hang. The error names the
      setting or the secret as for a missing file. It has no content of a file.
    * Criterion 4: the default `client_id` has one `-` for each character (Unicode code
      point) outside `A-Z a-z 0-9 _ -`, and at most 64 bytes.
    * Criterion 5: `Limits.load!/1` raises `Config.Error` for settings that are not a map.
    * Criterion 6: one `Config.Error` has all errors of `Config`, `Config.Oidc`,
      `Config.Broker` and `Config.Limits`, in this order. The text has the shape of today:
      one line `invalid configuration:`, then one line `  - <error>` for each error. An
      error that two loaders report (the `[oidc]` table checks) is there one time, at its
      first place.
    * `Config.Oidc.load!/2` needs `public_host` of the first loader for the redirect URI.
      With no `public_host`, the message has the `public_host` error and all other `[oidc]`
      errors. It has no redirect URI error, because this is the same error a second time.
    * A settings file that cannot be read or parsed gives only its own error: there are no
      settings to check.

  A FIFO read that blocks holds the file server of the VM. See `FilesReadTest` for the
  reason of `with_fifo/2`.

  Not async: the tests set env vars.
  """
  use ExUnit.Case, async: false

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Config
  alias MqttLens.Config.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.Config.Oidc

  @moduletag :tmp_dir

  @project_root Path.expand("../..", __DIR__)
  @runtime_exs Path.join(@project_root, "config/runtime.exs")
  @limit 1_048_576
  @time_limit_ms 10_000

  @secret_key_base "marker-key-base-" <> String.duplicate("k", 64)
  @signing_salt "marker-signing-salt"
  @encryption_salt "marker-encryption-salt"
  @mqtt_password "marker-mqtt-password"
  @client_secret "marker-client-secret"

  @secrets %{
    "secret_key_base" => @secret_key_base,
    "signing_salt" => @signing_salt,
    "encryption_salt" => @encryption_salt,
    "mqtt_password" => @mqtt_password,
    "oidc_client_secret" => @client_secret
  }

  # Each file, and the text that names it in the error.
  @files [
    {"mqtt-lens.toml", "mqtt-lens.toml cannot be read"},
    {"secret_key_base", "secret secret_key_base is missing or unreadable"},
    {"signing_salt", "secret signing_salt is missing or unreadable"},
    {"encryption_salt", "secret encryption_salt is missing or unreadable"},
    {"mqtt_password", "secret mqtt_password is missing or unreadable"},
    {"oidc_client_secret", "oidc.client_secret_file cannot be read"}
  ]

  @top """
  public_host = "lens.example.org"
  check_origin = ["https://lens.example.org", "https://lens-alt.example.org"]
  trusted_proxies = ["10.0.0.0/8"]
  """

  @oidc """
  [oidc]
  issuer = "https://id.example.org/realms/lens"
  client_id = "mqtt-lens"
  client_secret_file = "@SECRET_FILE@"
  """

  @broker """
  [broker]
  host = "broker.example.org"
  username = "mqtt-lens"
  """

  @limits """
  [limits]
  history_per_topic = 20
  """

  @roles """
  [[roles]]
  name = "viewer"
  groups = ["lens-viewers"]
  allow = ["plant/#"]
  """

  setup do
    names = ~w(HOSTNAME MQTT_LENS_CONFIG MQTT_LENS_SECRETS_DIR PHX_SERVER PORT)
    saved = Map.new(names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    System.delete_env("PHX_SERVER")
    System.delete_env("PORT")
    System.put_env("HOSTNAME", "mqtt-lens-7c9f8d6b5-x2x4z")
    :ok
  end

  # Writes the settings file and all secret files in one directory.
  defp write_files(dir, parts) do
    for {name, content} <- @secrets, do: File.write!(Path.join(dir, name), content <> "\n")

    toml =
      parts
      |> Enum.join("\n")
      |> String.replace("@SECRET_FILE@", Path.join(dir, "oidc_client_secret"))

    File.write!(Path.join(dir, "mqtt-lens.toml"), toml)
    dir
  end

  defp write_valid(dir), do: write_files(dir, [@top, @oidc, @broker, @limits, @roles])

  # Reads prod runtime.exs in its own process with a time limit.
  # Returns {:ok, app_env}, {:raised, exception} or :time_limit.
  defp startup(dir, secrets_dir \\ nil) do
    System.put_env("MQTT_LENS_CONFIG", Path.join(dir, "mqtt-lens.toml"))
    System.put_env("MQTT_LENS_SECRETS_DIR", secrets_dir || dir)

    parent = self()
    tag = make_ref()

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          try do
            {:ok, ConfigReader.read!(@runtime_exs, env: :prod, target: :host)[:mqtt_lens]}
          rescue
            error -> {:raised, error}
          end

        send(parent, {tag, result})
      end)

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        flunk("the startup process ended with no result")
    after
      @time_limit_ms ->
        Process.exit(pid, :kill)
        :time_limit
    end
  end

  # The message of the one Config.Error. It never has the content of a file.
  defp startup_error(dir, secrets_dir \\ nil) do
    case startup(dir, secrets_dir) do
      {:raised, %Config.Error{} = error} ->
        message = Exception.message(error)
        assert byte_size(message) < 10_000

        for {name, content} <- @secrets do
          refute inspect(error, printable_limit: :infinity) =~ content,
                 "the error has the content of #{name}"
        end

        message

      {:raised, error} ->
        flunk("startup raises #{inspect(error.__struct__)}, not MqttLens.Config.Error")

      {:ok, _app_env} ->
        flunk("startup accepts the config")

      :time_limit ->
        flunk("startup blocks for more than #{@time_limit_ms} ms")
    end
  end

  # The errors of a message, in order.
  defp error_lines(message) do
    assert ["invalid configuration:" | lines] = String.split(message, "\n")

    for line <- lines do
      assert "  - " <> error = line
      error
    end
  end

  # The errors of one loader when it runs alone.
  defp loader_errors(fun) do
    fun.()
    []
  rescue
    error in Config.Error -> error |> Exception.message() |> error_lines()
  end

  # The union of the errors of the four loaders, each one time, in order.
  defp separate_errors(dir) do
    settings = Config.read_settings!(Path.join(dir, "mqtt-lens.toml"))
    url = [host: settings["public_host"], port: 443, scheme: "https"]

    [
      fn -> Config.load!(settings, dir) end,
      fn -> Oidc.load!(settings, url) end,
      fn -> Broker.load!(settings, dir) end,
      fn -> Limits.load!(settings) end
    ]
    |> Enum.flat_map(&loader_errors/1)
    |> Enum.uniq()
  end

  # Makes a FIFO at `path`. The shell frees a blocked read when the port closes.
  defp with_fifo(path, fun) do
    File.rm!(path)
    {_, 0} = System.cmd("mkfifo", [path], stderr_to_stdout: true)

    script = ~S(read -r _; exec 3<>"$0"; sleep 0.2)
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", script, path]])

    try do
      fun.()
    after
      Port.close(port)
    end
  end

  describe "criterion 3: a file that is not a regular file of at most 1 MiB" do
    for {name, text} <- @files do
      @name name
      @text text

      test "#{name} is a FIFO: startup stops at once", %{tmp_dir: dir} do
        write_valid(dir)

        with_fifo(Path.join(dir, @name), fn ->
          assert startup_error(dir) =~ @text
        end)
      end

      test "#{name} is a symlink to a device: startup stops", %{tmp_dir: dir} do
        write_valid(dir)
        path = Path.join(dir, @name)
        File.rm!(path)
        File.ln_s!("/dev/null", path)
        assert startup_error(dir) =~ @text
      end

      # The content is valid without the spaces at the end, so only the size is wrong.
      test "#{name} is larger than 1 MiB: startup stops", %{tmp_dir: dir} do
        write_valid(dir)
        path = Path.join(dir, @name)
        content = File.read!(path)
        File.write!(path, [content, String.duplicate(" ", @limit + 1 - byte_size(content))])
        assert File.stat!(path).size == @limit + 1
        assert startup_error(dir) =~ @text
      end
    end

    test "a secret that is a symlink to a regular file starts", %{tmp_dir: dir} do
      write_valid(dir)

      for name <- Map.keys(@secrets) do
        path = Path.join(dir, name)
        File.rename!(path, path <> ".data")
        File.ln_s!(name <> ".data", path)
      end

      assert {:ok, app_env} = startup(dir)
      assert app_env[:broker].password.() == @mqtt_password
      assert app_env[:oidc].client_secret.() == @client_secret
    end

    test "all faulty files are in one error", %{tmp_dir: dir} do
      write_valid(dir)

      for name <- ~w(signing_salt mqtt_password oidc_client_secret) do
        File.write!(Path.join(dir, name), String.duplicate("x", @limit + 1))
      end

      assert [signing_salt, client_secret, password] = dir |> startup_error() |> error_lines()
      assert signing_salt == "secret signing_salt is missing or unreadable"
      assert client_secret =~ ~r/\Aoidc\.client_secret_file cannot be read/
      assert password == "secret mqtt_password is missing or unreadable"
    end
  end

  describe "criterion 4: default client_id" do
    defp client_id(dir, hostname) do
      System.put_env("HOSTNAME", hostname)
      File.write!(Path.join(dir, "mqtt_password"), @mqtt_password)
      settings = %{"broker" => %{"host" => "broker.example.org", "username" => "mqtt-lens"}}
      Broker.load!(settings, dir).client_id
    end

    for {hostname, expected} <- [
          # 2, 3 and 4 bytes in UTF-8.
          {"pod-\u00E9", "mqtt-lens-pod--"},
          {"pod\u20ACa", "mqtt-lens-pod-a"},
          {"pod\u{1F980}a", "mqtt-lens-pod-a"},
          {"\u03B1\u03B2\u03B3", "mqtt-lens----"},
          {"\u00E9.\u00E9 x", "mqtt-lens-----x"}
        ] do
      @hostname hostname
      @expected expected

      test "#{hostname} gives one - for each character", %{tmp_dir: dir} do
        assert client_id(dir, @hostname) == @expected
      end
    end

    # The change of characters is before the cut: 53 characters of 2 bytes and one "x".
    test "the cut to 64 bytes counts the changed characters", %{tmp_dir: dir} do
      hostname = String.duplicate("\u00E9", 53) <> "xyz"
      expected = "mqtt-lens-" <> String.duplicate("-", 53) <> "x"
      assert byte_size(expected) == 64
      assert client_id(dir, hostname) == expected
    end

    test "a usual pod name does not change", %{tmp_dir: dir} do
      assert client_id(dir, "mqtt-lens-7c9f8d6b5-x2x4z") ==
               "mqtt-lens-mqtt-lens-7c9f8d6b5-x2x4z"

      assert client_id(dir, "Pod_0-a") == "mqtt-lens-Pod_0-a"
    end

    # System.put_env/2 refuses such a value, so a new VM gets it from a shell.
    test "a host name that is not valid UTF-8 gives a valid client_id", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mqtt_password"), @mqtt_password)

      code = """
      [dir] = System.argv()
      settings = %{"broker" => %{"host" => "broker.example.org", "username" => "mqtt-lens"}}
      IO.puts("client_id=" <> MqttLens.Config.Broker.load!(settings, dir).client_id)
      """

      script = ~S[HOSTNAME=$(printf 'pod-\377\303x'); export HOSTNAME; exec "$@"]
      ebin = Path.join(Mix.Project.app_path(), "ebin")
      elixir = System.find_executable("elixir")
      args = ["-c", script, "sh", elixir, "-pa", ebin, "-e", code, dir]

      {out, status} = System.cmd("/bin/sh", args, stderr_to_stdout: true)

      assert status == 0, String.slice(inspect(out), 0, 2_000)
      assert [_, client_id] = Regex.run(~r/^client_id=(.*)$/m, out)
      assert client_id =~ ~r/\Amqtt-lens-pod-[A-Za-z0-9_-]*x\z/
      assert byte_size(client_id) <= 64
    end
  end

  describe "criterion 5: Limits.load!/1 with settings that are not a map" do
    for value <- [nil, [], [{"limits", %{}}], "limits", 42, :limits, {:ok, %{}}] do
      @value value

      test "#{inspect(value)} raises Config.Error" do
        error = assert_raise Config.Error, fn -> Limits.load!(@value) end
        assert Exception.message(error) =~ "settings must be a table"
      end
    end
  end

  describe "criterion 6: one error for the four loaders" do
    test "all four parts are faulty", %{tmp_dir: dir} do
      write_files(dir, [
        """
        public_host = "lens.example.org"
        check_origin = ["https://lens.example.org"]
        trusted_proxies = ["10.0.0.1/8"]
        """,
        """
        [oidc]
        issuer = "http://id.example.org/realms/lens"
        client_secret_file = "@SECRET_FILE@"
        scopes = ["groups"]
        """,
        """
        [broker]
        host = "broker.example.org"
        port = 0
        """,
        """
        [limits]
        batch_max = 0
        history_per_topic = "many"
        """,
        """
        [[roles]]
        name = "viewer"
        groups = []
        allow = ["plant/#"]
        """
      ])

      File.rm!(Path.join(dir, "signing_salt"))
      File.rm!(Path.join(dir, "mqtt_password"))

      errors = dir |> startup_error() |> error_lines()

      expected = [
        # Config
        "trusted_proxies entry",
        "oidc.issuer must be an https:// URL",
        "secret signing_salt is missing",
        "role \"viewer\"",
        # Config.Oidc; the issuer error is there already.
        "oidc.client_id is missing",
        "oidc.scopes must be",
        # Config.Broker
        "broker.username is missing",
        "broker.port must be",
        "secret mqtt_password is missing",
        # Config.Limits
        "limits.history_per_topic must be",
        "limits.batch_max must be"
      ]

      assert length(errors) == length(expected), Enum.join(errors, "\n")

      for {error, start} <- Enum.zip(errors, expected) do
        assert String.starts_with?(error, start), "#{inspect(error)} is not #{inspect(start)}"
      end

      assert errors == separate_errors(dir)
    end

    @bad_top """
    public_host = "lens.example.org"
    check_origin = ["https://other.example.org"]
    """
    @bad_oidc """
    [oidc]
    issuer = "https://id.example.org/realms/lens"
    client_secret_file = "@SECRET_FILE@"
    logout = "none"
    """
    @bad_broker """
    [broker]
    host = "broker.example.org"
    tls = "yes"
    """
    @bad_limits """
    [limits]
    ingest_queue_max = 1017
    """

    for {label, parts, starts} <- [
          {"Config and Limits", [@bad_top, @oidc, @broker, @bad_limits],
           ["check_origin", "limits.ingest_queue_max"]},
          {"Config and Oidc", [@bad_top, @bad_oidc, @broker, @limits],
           ["check_origin", "oidc.client_id", "oidc.logout"]},
          {"Oidc and Broker", [@top, @bad_oidc, @bad_broker, @limits],
           ["oidc.client_id", "oidc.logout", "broker.username", "broker.tls"]},
          {"Oidc and Limits", [@top, @bad_oidc, @broker, @bad_limits],
           ["oidc.client_id", "oidc.logout", "limits.ingest_queue_max"]},
          {"Broker and Limits", [@top, @oidc, @bad_broker, @bad_limits],
           ["broker.username", "broker.tls", "limits.ingest_queue_max"]},
          {"a missing [oidc] and a missing [broker]", [@top, @bad_limits],
           ["oidc is missing", "broker is missing", "limits.ingest_queue_max"]},
          {"tables that are not tables",
           [@top, "oidc = \"x\"\nbroker = 5\nlimits = true\nroles = 1\n"],
           [
             "oidc must be a table",
             "roles must be a list",
             "broker must be a table",
             "limits must be a table"
           ]},
          {"only Oidc", [@top, @bad_oidc, @broker, @limits], ["oidc.client_id", "oidc.logout"]},
          {"only Limits", [@top, @oidc, @broker, @bad_limits], ["limits.ingest_queue_max"]}
        ] do
      @parts parts
      @starts starts

      test "faulty: #{label}", %{tmp_dir: dir} do
        write_files(dir, @parts)
        errors = dir |> startup_error() |> error_lines()

        assert length(errors) == length(@starts), Enum.join(errors, "\n")

        for {error, start} <- Enum.zip(errors, @starts) do
          assert String.starts_with?(error, start), "#{inspect(error)} is not #{inspect(start)}"
        end

        assert errors == separate_errors(dir)
      end
    end

    # The redirect URI of Config.Oidc needs public_host of Config.
    test "no public_host: the other [oidc] errors are there, and no redirect URI error",
         %{tmp_dir: dir} do
      top = ~s(check_origin = ["https://lens.example.org"]\n)
      write_files(dir, [top, @bad_oidc, @bad_broker, @bad_limits])
      errors = dir |> startup_error() |> error_lines()

      starts = [
        "public_host is missing",
        "oidc.client_id is missing",
        "oidc.logout must be",
        "broker.username is missing",
        "broker.tls must be",
        "limits.ingest_queue_max"
      ]

      assert length(errors) == length(starts), Enum.join(errors, "\n")

      for {error, start} <- Enum.zip(errors, starts) do
        assert String.starts_with?(error, start), "#{inspect(error)} is not #{inspect(start)}"
      end
    end

    test "a missing secrets directory: the errors of Config and Broker", %{tmp_dir: dir} do
      write_valid(dir)
      missing = Path.join(dir, "no-such-dir")

      assert dir |> startup_error(missing) |> error_lines() == [
               "secrets directory #{missing} does not exist",
               "secret mqtt_password is missing or unreadable"
             ]
    end

    test "a settings file that does not parse gives only its own error", %{tmp_dir: dir} do
      write_files(dir, [@top, "not valid\n", @bad_broker])
      message = startup_error(dir)
      assert message =~ "unsupported or invalid syntax"
      refute message =~ "broker.username"
    end
  end

  describe "criterion 6: all parts are correct" do
    test "the app values are the same as before", %{tmp_dir: dir} do
      write_valid(dir)
      assert {:ok, app_env} = startup(dir)

      {password, broker} = Map.pop!(app_env[:broker], :password)
      {client_secret, oidc} = Map.pop!(app_env[:oidc], :client_secret)

      assert is_function(password, 0) and password.() == @mqtt_password
      assert is_function(client_secret, 0) and client_secret.() == @client_secret

      assert broker == %{
               host: "broker.example.org",
               port: 1883,
               tls: false,
               ca_file: nil,
               anonymous: false,
               username: "mqtt-lens",
               protocol_version: "5.0",
               client_id: "mqtt-lens-mqtt-lens-7c9f8d6b5-x2x4z",
               subscribe_roots: ["#"]
             }

      assert oidc == %{
               issuer: "https://id.example.org/realms/lens",
               insecure_http_issuer: false,
               client_id: "mqtt-lens",
               scopes: ["openid"],
               groups_claim: "groups",
               groups_source: "id_token",
               logout: "auto",
               redirect_uri: "https://lens.example.org/auth/callback"
             }

      assert app_env[:limits] == %{
               max_topics: 50_000,
               max_topic_bytes: 1_024,
               max_payload_bytes: 262_144,
               history_per_topic: 20,
               byte_budget: 268_435_456,
               batch_max: 500,
               batch_interval_ms: 250,
               ingest_queue_max: 1_000,
               max_packet_bytes: 264_192
             }

      assert app_env[:oidc_origin] == "https://id.example.org"
      assert app_env[:oidc_insecure_http_issuer] == false
      assert app_env[:trusted_proxies] == [{{10, 0, 0, 0}, 8}]
      assert [%{name: "viewer"}] = app_env[:roles]

      settings = Config.read_settings!(Path.join(dir, "mqtt-lens.toml"))
      app_config = Config.load!(settings, dir)
      assert app_env[:roles] == app_config.roles

      assert Enum.sort(app_env[MqttLensWeb.Endpoint]) ==
               Enum.sort(
                 url: [host: "lens.example.org", port: 443, scheme: "https"],
                 http: [port: 4000, ip: {0, 0, 0, 0, 0, 0, 0, 0}],
                 check_origin: ["https://lens.example.org", "https://lens-alt.example.org"],
                 secret_key_base: @secret_key_base,
                 session_signing_salt: @signing_salt,
                 session_encryption_salt: @encryption_salt,
                 live_view: [signing_salt: app_config.live_view_salt]
               )

      assert app_env[MqttLensWeb.OpsEndpoint] == [http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}]]

      # Sending is off when the file has no [publish] table (ml-orl.3).
      assert %{enabled: false} = app_env[:publish]

      # No other key: runtime.exs puts no loader result in a new place.
      assert app_env |> Keyword.keys() |> Enum.sort() ==
               Enum.sort([
                 :broker,
                 :limits,
                 :oidc,
                 :oidc_insecure_http_issuer,
                 :oidc_origin,
                 :publish,
                 :roles,
                 :trusted_proxies,
                 MqttLensWeb.Endpoint,
                 MqttLensWeb.OpsEndpoint
               ])
    end

    test "anonymous = true starts with no password", %{tmp_dir: dir} do
      broker = "[broker]\nhost = \"broker.example.org\"\nanonymous = true\n"
      write_files(dir, [@top, @oidc, broker])
      File.rm!(Path.join(dir, "mqtt_password"))
      assert {:ok, app_env} = startup(dir)
      assert app_env[:broker].anonymous == true
      assert app_env[:broker].password == nil
    end
  end
end
