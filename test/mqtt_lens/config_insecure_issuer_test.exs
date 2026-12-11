defmodule MqttLens.ConfigInsecureIssuerTest do
  @moduledoc """
  The `insecure_http_issuer` key of the `[oidc]` table and the `http://` issuer
  origin with a port (ml-afc.1).

  Specs: features/oidc-login.md "Test and development exception: http issuer",
  features/web-security.md (CSP form-action <issuer-origin>).

  Contract under test:

    * `MqttLens.Config.load!/2` accepts the key `insecure_http_issuer` in the
      `[oidc]` table. It is a boolean, default `false`. The result map has the
      key `:insecure_http_issuer` (boolean) and `:issuer_origin`.
    * With the key `false` or absent, each `http://` issuer raises
      `MqttLens.Config.Error`. With the key `true`, an `http://` issuer loads.
      `issuer_origin` is `"http://<host>:<port>"`, or `"http://<host>"` when the
      port is 80 or absent. All other issuer rules do not change.
    * `MqttLens.Config.log_startup_warning/1` takes the map from `load!/2` (it
      reads only `:insecure_http_issuer` and `:issuer_origin`). With the key
      `true` it logs exactly one `INSECURE:` warning at level `:error`. With the
      key `false` it logs nothing. `load!/2` itself does not log.
    * `MqttLens.Application.start/2` calls `log_startup_warning/1` before
      `Supervisor.start_link/2` (thus before the endpoint accepts requests).
    * Prod `config/runtime.exs` puts the checked key in
      `:mqtt_lens, :oidc_insecure_http_issuer` and the origin in
      `:mqtt_lens, :oidc_origin`.

  Not async: some tests set environment variables and the app env.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  import ExUnit.CaptureLog

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Config

  @secret_key_base String.duplicate("k", 64) <> "-secret-key-base-insecure-test"
  @signing_salt "signing-salt-insecure-test"
  @encryption_salt "encryption-salt-insecure-test"
  @mqtt_password "Pw-insecure-issuer-test-3b7d"

  @project_root Path.expand("../..", __DIR__)
  @runtime_exs Path.join(@project_root, "config/runtime.exs")
  @application_ex Path.join(@project_root, "lib/mqtt_lens/application.ex")
  @image_toml Path.join(@project_root, "test/support/image/mqtt-lens.toml")

  # Environment variable names that must not turn the exception on.
  @env_names ~w(INSECURE_HTTP_ISSUER MQTT_LENS_INSECURE_HTTP_ISSUER OIDC_INSECURE_HTTP_ISSUER
                MQTT_LENS_OIDC_INSECURE_HTTP_ISSUER insecure_http_issuer)

  # Metadata that the Logger adds to each entry.
  @logger_meta_keys [:time, :pid, :gl, :mfa, :file, :line, :domain, :application]

  @broker_toml """
  [broker]
  host = "broker.test"
  username = "mqtt-lens"
  """

  # ml-afc.3 (test data only): prod config/runtime.exs requires the [oidc]
  # client keys. read_prod_runtime/2 writes a fake client secret to the temp
  # dir and puts its path in place of @client_secret_file.
  @client_secret_file "<oidc-client-secret-file>"

  defp settings(oidc) do
    %{
      "public_host" => "lens.example.org",
      "check_origin" => ["https://lens.example.org"],
      "oidc" => oidc
    }
  end

  defp oidc(issuer, key) do
    case key do
      :absent -> %{"issuer" => issuer}
      value -> %{"issuer" => issuer, "insecure_http_issuer" => value}
    end
  end

  defp write_secrets(dir) do
    secrets = Path.join(dir, "secrets")
    File.mkdir_p!(secrets)
    File.write!(Path.join(secrets, "secret_key_base"), @secret_key_base)
    File.write!(Path.join(secrets, "signing_salt"), @signing_salt)
    File.write!(Path.join(secrets, "encryption_salt"), @encryption_salt)
    File.write!(Path.join(secrets, "mqtt_password"), @mqtt_password)
    secrets
  end

  defp load(issuer, key, dir), do: Config.load!(settings(oidc(issuer, key)), write_secrets(dir))

  defp load_error(issuer, key, dir) do
    error =
      assert_raise Config.Error, fn ->
        Config.load!(settings(oidc(issuer, key)), write_secrets(dir))
      end

    Exception.message(error)
  end

  defp toml_value(true), do: "true"
  defp toml_value(false), do: "false"

  defp prod_toml(issuer, key) do
    key_line =
      case key do
        :absent -> ""
        value -> "insecure_http_issuer = #{toml_value(value)}\n"
      end

    """
    public_host = "lens.example.org"
    check_origin = ["https://lens.example.org"]

    [oidc]
    issuer = "#{issuer}"
    client_id = "mqtt-lens"
    client_secret_file = "#{@client_secret_file}"
    #{key_line}
    #{@broker_toml}
    """
  end

  defp read_prod_runtime(dir, toml) do
    path = Path.join(dir, "mqtt-lens.toml")
    secret_path = Path.join(dir, "oidc_client_secret")
    File.write!(secret_path, "fake-oidc-client-secret-insecure-issuer-test\n")
    File.write!(path, String.replace(toml, @client_secret_file, secret_path))
    secrets_dir = write_secrets(dir)

    vars = ~w(MQTT_LENS_CONFIG MQTT_LENS_SECRETS_DIR PHX_SERVER)
    saved = Map.new(vars, &{&1, System.get_env(&1)})

    try do
      System.delete_env("PHX_SERVER")
      System.put_env("MQTT_LENS_CONFIG", path)
      System.put_env("MQTT_LENS_SECRETS_DIR", secrets_dir)
      ConfigReader.read!(@runtime_exs, env: :prod, target: :host)
    after
      restore_env(saved)
    end
  end

  defp restore_env(saved) do
    Enum.each(saved, fn
      {name, nil} -> System.delete_env(name)
      {name, value} -> System.put_env(name, value)
    end)
  end

  defp with_env_true(fun) do
    saved = Map.new(@env_names, &{&1, System.get_env(&1)})

    try do
      Enum.each(@env_names, &System.put_env(&1, "true"))
      fun.()
    after
      restore_env(saved)
    end
  end

  defp app_env(config, key), do: config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(key)

  describe "criterion 1: the key, its default and its type" do
    test "the key is accepted with true and false", %{tmp_dir: dir} do
      assert %{insecure_http_issuer: true} =
               load("https://id.example.org/realms/lens", true, dir)

      assert %{insecure_http_issuer: false} =
               load("https://id.example.org/realms/lens", false, dir)
    end

    test "the default is false", %{tmp_dir: dir} do
      assert %{insecure_http_issuer: false} =
               load("https://id.example.org/realms/lens", :absent, dir)
    end

    for {label, value} <- [
          {"the string \"true\"", "true"},
          {"the integer 1", 1},
          {"the string \"yes\"", "yes"},
          {"the integer 0", 0},
          {"the string \"false\"", "false"},
          {"a list", [true]}
        ] do
      @value value

      test "#{label} raises Config.Error that names the key", %{tmp_dir: dir} do
        message = load_error("https://id.example.org/realms/lens", @value, dir)
        assert message =~ "insecure_http_issuer"
      end

      test "#{label} with an http issuer raises Config.Error", %{tmp_dir: dir} do
        message = load_error("http://localhost:8080/realms/x", @value, dir)
        assert message =~ "insecure_http_issuer"
      end
    end

    test "an env var with the key name does not turn it on (key absent, http issuer)",
         %{tmp_dir: dir} do
      with_env_true(fn ->
        message = load_error("http://localhost:8080/realms/x", :absent, dir)
        assert message =~ "issuer"

        assert %{insecure_http_issuer: false} =
                 load("https://id.example.org/realms/lens", :absent, dir)
      end)
    end

    test "an env var with the key name does not turn it on in prod runtime.exs",
         %{tmp_dir: dir} do
      with_env_true(fn ->
        assert_raise Config.Error, fn ->
          read_prod_runtime(dir, prod_toml("http://localhost:8080/realms/x", :absent))
        end
      end)
    end

    test "an app env value does not turn it on (key absent, http issuer)", %{tmp_dir: dir} do
      saved = Application.get_env(:mqtt_lens, :oidc_insecure_http_issuer, :unset)

      try do
        Application.put_env(:mqtt_lens, :oidc_insecure_http_issuer, true)
        assert load_error("http://localhost:8080/realms/x", :absent, dir) =~ "issuer"
      after
        case saved do
          :unset -> Application.delete_env(:mqtt_lens, :oidc_insecure_http_issuer)
          value -> Application.put_env(:mqtt_lens, :oidc_insecure_http_issuer, value)
        end
      end
    end
  end

  describe "criterion 2: fail closed with the key false or absent" do
    for issuer <- ["http://host", "http://host:8080", "http://localhost:8080/realms/x"],
        key <- [false, :absent] do
      @issuer issuer
      @key key

      test "#{issuer} with the key #{inspect(key)} raises Config.Error", %{tmp_dir: dir} do
        assert load_error(@issuer, @key, dir) =~ "issuer"
      end
    end

    test "prod runtime.exs with an http issuer and the key false stops", %{tmp_dir: dir} do
      assert_raise Config.Error, fn ->
        read_prod_runtime(dir, prod_toml("http://localhost:8080/realms/x", false))
      end
    end
  end

  describe "criterion 3: the key true and an http issuer" do
    for {issuer, origin} <- [
          {"http://localhost:8080/realms/x", "http://localhost:8080"},
          {"http://idp.test:8080", "http://idp.test:8080"},
          {"http://127.0.0.1:8080/realms/example", "http://127.0.0.1:8080"},
          {"http://idp.test:443/realms/x", "http://idp.test:443"},
          {"http://idp.test:65535/realms/x", "http://idp.test:65535"},
          {"http://idp.test:08080/realms/x", "http://idp.test:8080"},
          {"http://idp.test:80/realms/x", "http://idp.test"},
          {"http://idp.test:80", "http://idp.test"},
          {"http://idp.test/realms/x", "http://idp.test"},
          {"http://idp.test", "http://idp.test"}
        ] do
      @issuer issuer
      @origin origin

      test "#{issuer} loads with issuer_origin #{origin}", %{tmp_dir: dir} do
        config = load(@issuer, true, dir)

        assert config.issuer == @issuer
        assert config.issuer_origin == @origin
        assert config.insecure_http_issuer == true
      end
    end

    for {label, issuer} <- [
          {"a semicolon in the host", "http://kc.example;script-src *"},
          {"a comma in the host", "http://kc.example,http://evil.example"},
          {"a space in the host", "http://kc.example script-src"},
          {"an underscore in the host", "http://kc_example:8080/realms/x"},
          {"a percent sign in the host", "http://kc%2eexample:8080/realms/x"},
          {"a host that starts with a dot", "http://.kc.example:8080"},
          {"no host", "http://"},
          {"no host with a port", "http://:8080/realms/x"},
          {"user info with a password", "http://u:p@kc.example:8080/realms/x"},
          {"user info without a password", "http://u@kc.example:8080/realms/x"},
          {"a query after the host", "http://kc.example:8080?a=1"},
          {"a fragment after the host", "http://kc.example:8080#frag"},
          {"CR/LF in the host", "http://kc.example\r\nx: y"},
          {"LF in the path", "http://kc.example:8080/realms/x\ny"},
          {"a NUL in the path", "http://kc.example:8080/realms/\0x"},
          {"a DEL in the path", "http://kc.example:8080/realms/\x7Fx"},
          {"a tab in the path", "http://kc.example:8080/realms/\tx"},
          {"port 0", "http://kc.example:0/realms/x"},
          {"port 65536", "http://kc.example:65536/realms/x"},
          {"port 99999", "http://kc.example:99999/realms/x"},
          {"an empty port", "http://kc.example:/realms/x"},
          {"a scheme in upper case", "HTTP://kc.example:8080/realms/x"},
          {"another scheme", "ftp://kc.example/realms/x"},
          {"a scheme with no slashes", "http:kc.example:8080"},
          {"not a string", 42}
        ] do
      @issuer issuer

      test "#{label} still raises Config.Error with the key true", %{tmp_dir: dir} do
        assert load_error(@issuer, true, dir) =~ "issuer"
      end
    end
  end

  describe "criterion 4: the key true and an https issuer" do
    for {issuer, origin} <- [
          {"https://id.example.org/realms/lens", "https://id.example.org"},
          {"https://kc.example:443/realms/x", "https://kc.example"},
          {"https://kc.example:8443/realms/x", "https://kc.example:8443"},
          {"https://kc.example:80/realms/x", "https://kc.example:80"}
        ] do
      @issuer issuer
      @origin origin

      test "#{issuer} gives the same result as with the key false", %{tmp_dir: dir} do
        on = load(@issuer, true, dir)
        off = load(@issuer, false, dir)

        assert on.issuer_origin == @origin
        assert off.issuer_origin == @origin
        assert on.insecure_http_issuer == true
        assert off.insecure_http_issuer == false
        assert Map.delete(on, :insecure_http_issuer) == Map.delete(off, :insecure_http_issuer)
      end
    end

    test "a bad https issuer still raises with the key true", %{tmp_dir: dir} do
      assert load_error("https://u@kc.example/realms/x", true, dir) =~ "issuer"
      assert load_error("https://kc.example:0/realms/x", true, dir) =~ "issuer"
    end
  end

  describe "criterion 5: the INSECURE: startup warning" do
    setup :attach_log_probe

    for {label, issuer} <- [
          {"an http issuer", "http://localhost:8080/realms/secretpath-q7"},
          {"an https issuer", "https://kc.example:8443/realms/secretpath-q7"}
        ] do
      @issuer issuer

      test "the key true with #{label} logs one :error INSECURE: warning", %{tmp_dir: dir} do
        config = load(@issuer, true, dir)

        log = capture_log(fn -> Config.log_startup_warning(config) end)

        assert [event] = probe_events()
        assert event.level == :error

        text = event_text(event)
        assert String.starts_with?(text, "INSECURE:")
        assert log =~ "INSECURE:"

        lower = String.downcase(text)
        assert lower =~ "oidc", "the text must name OIDC traffic: #{text}"
        assert lower =~ "tls", "the text must say that there is no TLS: #{text}"
        assert lower =~ "attacker", "the text must name the attacker: #{text}"
        assert lower =~ "network", "the text must name the network: #{text}"
        assert lower =~ "read", "the text must say that tokens can be read: #{text}"
        assert lower =~ "change", "the text must say that tokens can be changed: #{text}"
        assert lower =~ "token", "the text must name tokens: #{text}"
        assert lower =~ "unsafe", "the text must say that it is unsafe: #{text}"
        assert lower =~ "production", "the text must name production: #{text}"

        # No config value other than the issuer origin.
        values = Enum.map(event.meta, fn {_key, value} -> inspect(value, limit: :infinity) end)

        for forbidden <- [
              "secretpath-q7",
              @secret_key_base,
              @signing_salt,
              @encryption_salt,
              @mqtt_password,
              config.live_view_salt
            ] do
          refute text =~ forbidden
          refute log =~ forbidden
          for value <- values, do: refute(value =~ forbidden)
        end

        added = event.meta |> Map.keys() |> Kernel.--(@logger_meta_keys)
        refute :issuer in added
      end
    end

    test "the key false logs nothing", %{tmp_dir: dir} do
      config = load("https://id.example.org/realms/lens", false, dir)

      log = capture_log(fn -> Config.log_startup_warning(config) end)

      assert probe_events() == []
      refute log =~ "INSECURE:"
    end

    test "the key absent logs nothing", %{tmp_dir: dir} do
      config = load("https://id.example.org/realms/lens", :absent, dir)

      log = capture_log(fn -> Config.log_startup_warning(config) end)

      assert probe_events() == []
      refute log =~ "INSECURE:"
    end

    test "load!/2 itself logs nothing (the key true and false)", %{tmp_dir: dir} do
      log =
        capture_log(fn ->
          load("http://localhost:8080/realms/x", true, dir)
          load("https://id.example.org/realms/lens", false, dir)
        end)

      assert probe_events() == []
      refute log =~ "INSECURE:"
    end

    test "application.ex calls the warning before the supervisor starts the endpoint" do
      ast = @application_ex |> File.read!() |> Code.string_to_quoted!()

      start_body =
        ast
        |> collect(fn
          {:def, _, [{:start, _, [_, _]} | _]} = node -> [node]
          _ -> []
        end)
        |> case do
          [start] -> start
          other -> flunk("expected one def start/2 in application.ex, got #{length(other)}")
        end

      warning_lines =
        collect(start_body, fn
          {{:., meta, [{:__aliases__, _, segments}, :log_startup_warning]}, _, [_]} ->
            if List.last(segments) in [:Config, :Oidc], do: [meta[:line]], else: []

          _ ->
            []
        end)

      start_link_lines =
        collect(start_body, fn
          {{:., meta, [{:__aliases__, _, [:Supervisor]}, :start_link]}, _, _} -> [meta[:line]]
          _ -> []
        end)

      assert [warning_line] = warning_lines,
             "start/2 must call Config.log_startup_warning/1 exactly one time"

      assert [start_link_line] = start_link_lines,
             "start/2 must call Supervisor.start_link/2 exactly one time"

      assert warning_line < start_link_line,
             "the INSECURE: warning must come before the endpoint starts"
    end
  end

  describe "criterion 7: prod runtime.exs" do
    test "the key true and an http issuer put the key and the http origin in the app env",
         %{tmp_dir: dir} do
      config = read_prod_runtime(dir, prod_toml("http://localhost:8080/realms/x", true))

      assert app_env(config, :oidc_insecure_http_issuer) == true
      assert app_env(config, :oidc_origin) == "http://localhost:8080"
    end

    test "the key true and an http issuer on port 80 give an origin with no port",
         %{tmp_dir: dir} do
      config = read_prod_runtime(dir, prod_toml("http://idp.test:80/realms/x", true))

      assert app_env(config, :oidc_origin) == "http://idp.test"
    end

    test "the key absent puts false in the app env", %{tmp_dir: dir} do
      config = read_prod_runtime(dir, prod_toml("https://id.example.org/realms/lens", :absent))

      assert app_env(config, :oidc_insecure_http_issuer) == false
      assert app_env(config, :oidc_origin) == "https://id.example.org"
    end

    test "the key false puts false in the app env", %{tmp_dir: dir} do
      config = read_prod_runtime(dir, prod_toml("https://kc.example:8443/realms/x", false))

      assert app_env(config, :oidc_insecure_http_issuer) == false
      assert app_env(config, :oidc_origin) == "https://kc.example:8443"
    end

    test "a non-boolean key in the file stops prod startup", %{tmp_dir: dir} do
      toml =
        String.replace(
          prod_toml("https://id.example.org/realms/lens", :absent),
          "[broker]",
          "insecure_http_issuer = \"true\"\n\n[broker]"
        )

      error = assert_raise Config.Error, fn -> read_prod_runtime(dir, toml) end
      assert Exception.message(error) =~ "insecure_http_issuer"
    end

    test "runtime.exs and the image fixture do not set the key" do
      refute File.read!(@runtime_exs) =~ ~r/insecure_http_issuer\s*=/
      refute File.read!(@image_toml) =~ "insecure_http_issuer"
    end
  end

  describe "criterion 8: no file of this task turns the key on" do
    test "no config file and no image fixture sets insecure_http_issuer to true" do
      config_files = Path.wildcard(Path.join(@project_root, "config/*.exs"))

      for path <- config_files ++ [@image_toml] do
        content = File.read!(path)

        refute content =~ ~r/insecure_http_issuer\s*=\s*true/,
               "#{path} sets insecure_http_issuer = true"

        refute content =~ ~r/insecure_http_issuer"?\s*(=>|:|,)\s*true/,
               "#{path} sets insecure_http_issuer to true"
      end
    end
  end

  # AST helpers.

  defp collect(ast, fun) do
    {_ast, acc} =
      Macro.prewalk(ast, [], fn node, acc -> {node, acc ++ fun.(node)} end)

    acc
  end

  # Log probe helpers.

  defp attach_log_probe(_context) do
    id = :mqtt_lens_insecure_issuer_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
    :ok
  end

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

defmodule MqttLens.ConfigInsecureIssuerTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
