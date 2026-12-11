defmodule MqttLens.ConfigOidcTest do
  @moduledoc """
  The `[oidc]` table, the client secret file, the redirect URI and the
  LiveView `check_origin` list (ml-afc.3).

  Specs: features/oidc-login.md "Config values", "Redirect URI and post-logout
  URI of the app" (D1), "Test exception: http://localhost redirect URI" (rule 6,
  D2); features/web-security.md "Cross-site protection (T9)";
  architecture/deployment.md "Configuration and secrets".

  Contract under test:

    * `MqttLens.Config.Oidc.load!(settings, url)` takes the full parsed
      settings (string keys, the `"oidc"` key holds the table) and the endpoint
      `url` config as a keyword list with `:scheme`, `:host`, `:port` and an
      optional `:path` (the same shape as the Phoenix endpoint `url` config).
      It returns a map with the atom keys `issuer`, `insecure_http_issuer`,
      `client_id`, `client_secret`, `scopes`, `groups_claim`, `groups_source`,
      `logout` and `redirect_uri`.
    * `client_secret` is a 0-arity function that returns the trimmed content
      of the file `client_secret_file` (as `:broker` holds `password`). Thus
      neither `inspect/1` nor the Erlang `~p` format shows the secret.
    * `groups_source` and `logout` are the strings from the table.
    * `redirect_uri` is `<scheme>://<host>[:<port>]<path>/auth/callback`. The
      port is in it only when it is not the default port of the scheme.
    * On any problem it raises `MqttLens.Config.Error` with all errors in one
      message. The message names the bad key. It never contains the secret.
    * `MqttLens.Config.Oidc.check_origin(origins, oidc)` takes the checked
      `check_origin` list (from `MqttLens.Config.load!/2`) and the map from
      `load!/2`. It returns the list for the LiveView socket.
    * `MqttLens.Config.load!/2` accepts all `[oidc]` keys of "Config values".
    * Prod `config/runtime.exs` puts the map from `load!/2` in
      `:mqtt_lens, :oidc` and the result of `check_origin/2` in the endpoint
      `check_origin`.

  Not async: some tests set environment variables and the Logger level.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  import ExUnit.CaptureLog

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Config
  alias MqttLens.Config.Oidc

  @client_secret "Cs-fake-oidc-client-secret-9e4b71"
  @secret_key_base String.duplicate("k", 64) <> "-secret-key-base-oidc-test"
  @signing_salt "signing-salt-oidc-test"
  @encryption_salt "encryption-salt-oidc-test"
  @mqtt_password "Pw-oidc-config-test-5c2e"

  @project_root Path.expand("../..", __DIR__)
  @runtime_exs Path.join(@project_root, "config/runtime.exs")
  @image_fixtures Path.join(@project_root, "test/support/image")

  @https_issuer "https://id.example.org/realms/lens"
  @http_issuer "http://localhost:8080/realms/lens"
  @prod_url [scheme: "https", host: "lens.example.org", port: 443]
  @toml_origins ["https://lens.example.org", "https://lens-alt.example.org"]

  # Helpers.

  defp secret_file(dir, content \\ @client_secret, name \\ "oidc_client_secret") do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  defp oidc_table(dir, extra \\ %{}) do
    Map.merge(
      %{
        "issuer" => @https_issuer,
        "client_id" => "mqtt-lens",
        "client_secret_file" => secret_file(dir)
      },
      extra
    )
  end

  defp settings(oidc) do
    %{
      "public_host" => "lens.example.org",
      "check_origin" => @toml_origins,
      "oidc" => oidc
    }
  end

  defp load(oidc, url \\ @prod_url), do: Oidc.load!(settings(oidc), url)

  defp load_error(oidc, url \\ @prod_url) do
    error = assert_raise Config.Error, fn -> Oidc.load!(settings(oidc), url) end
    Exception.message(error)
  end

  defp insecure(dir, issuer \\ @http_issuer),
    do: oidc_table(dir, %{"issuer" => issuer, "insecure_http_issuer" => true})

  defp loopback_url(host, port), do: [scheme: "http", host: host, port: port]

  defp unreadable_secret(dir) do
    path = secret_file(dir, @client_secret <> "\n", "unreadable_secret")
    File.chmod!(path, 0o000)
    # The test is only valid when the file is really unreadable (not root).
    assert {:error, :eacces} = File.read(path)
    path
  end

  defp with_debug_log(fun) do
    level = Logger.level()
    Logger.configure(level: :debug)

    try do
      capture_log([level: :debug], fun)
    after
      Logger.configure(level: level)
    end
  end

  describe "criterion 1: the [oidc] keys" do
    test "all eight keys are accepted together", %{tmp_dir: dir} do
      oidc =
        oidc_table(dir, %{
          "scopes" => ["openid", "groups"],
          "groups_claim" => "groups",
          "groups_source" => "userinfo",
          "logout" => "local",
          "insecure_http_issuer" => false
        })

      config = load(oidc)

      assert config.issuer == @https_issuer
      assert config.client_id == "mqtt-lens"
      assert config.scopes == ["openid", "groups"]
      assert config.groups_claim == "groups"
      assert config.groups_source == "userinfo"
      assert config.logout == "local"
      assert config.insecure_http_issuer == false
    end

    for key <- ["client_sekret", "redirect_uri", "post_logout_redirect_uri", "client_secret"] do
      @key key

      test "the unknown key #{key} raises Config.Error that names it", %{tmp_dir: dir} do
        message = load_error(oidc_table(dir, %{@key => "x"}))
        assert message =~ @key
        assert message =~ ~r/unknown/i
      end
    end

    test "the issuer is required", %{tmp_dir: dir} do
      assert load_error(Map.delete(oidc_table(dir), "issuer")) =~ "issuer"
    end

    test "a missing [oidc] table raises Config.Error" do
      error =
        assert_raise Config.Error, fn ->
          Oidc.load!(Map.delete(settings(%{}), "oidc"), @prod_url)
        end

      assert Exception.message(error) =~ "oidc"
    end

    test "an [oidc] value that is not a table raises Config.Error" do
      error = assert_raise Config.Error, fn -> Oidc.load!(settings("x"), @prod_url) end
      assert Exception.message(error) =~ "oidc"
    end

    test "MqttLens.Config.load!/2 accepts all eight [oidc] keys", %{tmp_dir: dir} do
      secrets = Path.join(dir, "secrets")
      File.mkdir_p!(secrets)
      File.write!(Path.join(secrets, "secret_key_base"), @secret_key_base)
      File.write!(Path.join(secrets, "signing_salt"), @signing_salt)
      File.write!(Path.join(secrets, "encryption_salt"), @encryption_salt)

      oidc =
        oidc_table(dir, %{
          "scopes" => ["openid"],
          "groups_claim" => "groups",
          "groups_source" => "id_token",
          "logout" => "auto",
          "insecure_http_issuer" => false
        })

      config = Config.load!(settings(oidc), secrets)
      assert config.issuer == @https_issuer
    end
  end

  describe "criterion 2: defaults" do
    test "scopes, groups_claim, groups_source and logout have their defaults",
         %{tmp_dir: dir} do
      config = load(oidc_table(dir))

      assert config.scopes == ["openid"]
      assert config.groups_claim == "groups"
      assert config.groups_source == "id_token"
      assert config.logout == "auto"
      assert config.insecure_http_issuer == false
    end
  end

  describe "criterion 2: client_id" do
    test "a missing client_id raises", %{tmp_dir: dir} do
      assert load_error(Map.delete(oidc_table(dir), "client_id")) =~ "client_id"
    end

    for {label, value} <- [
          {"an empty string", ""},
          {"an integer", 42},
          {"a list", ["mqtt-lens"]},
          {"a boolean", true}
        ] do
      @value value

      test "client_id that is #{label} raises", %{tmp_dir: dir} do
        assert load_error(oidc_table(dir, %{"client_id" => @value})) =~ "client_id"
      end
    end
  end

  describe "criterion 2: scopes" do
    for scopes <- [["openid", "profile"], ["profile", "openid", "groups"]] do
      @scopes scopes

      test "scopes #{inspect(scopes)} is accepted", %{tmp_dir: dir} do
        assert load(oidc_table(dir, %{"scopes" => @scopes})).scopes == @scopes
      end
    end

    for {label, value} <- [
          {"a string, not a list", "openid"},
          {"an empty list", []},
          {"a list without openid", ["profile", "groups"]},
          {"a list with an integer", ["openid", 1]},
          {"a list with a boolean", ["openid", true]},
          {"an integer", 42}
        ] do
      @value value

      test "scopes that is #{label} raises", %{tmp_dir: dir} do
        assert load_error(oidc_table(dir, %{"scopes" => @value})) =~ "scopes"
      end
    end
  end

  describe "criterion 2: groups_claim" do
    for claim <- ["roles", "https://example.org/groups"] do
      @claim claim

      test "groups_claim #{inspect(claim)} is accepted", %{tmp_dir: dir} do
        assert load(oidc_table(dir, %{"groups_claim" => @claim})).groups_claim == @claim
      end
    end

    for {label, value} <- [
          {"an empty string", ""},
          {"an integer", 1},
          {"a list", ["groups"]},
          {"a boolean", true}
        ] do
      @value value

      test "groups_claim that is #{label} raises", %{tmp_dir: dir} do
        assert load_error(oidc_table(dir, %{"groups_claim" => @value})) =~ "groups_claim"
      end
    end
  end

  describe "criterion 2: groups_source" do
    for source <- ["id_token", "userinfo"] do
      @source source

      test "groups_source #{inspect(source)} is accepted", %{tmp_dir: dir} do
        assert load(oidc_table(dir, %{"groups_source" => @source})).groups_source == @source
      end
    end

    for value <- ["ID_TOKEN", "id-token", "access_token", "", 1, true] do
      @value value

      test "groups_source #{inspect(value)} raises", %{tmp_dir: dir} do
        assert load_error(oidc_table(dir, %{"groups_source" => @value})) =~ "groups_source"
      end
    end
  end

  describe "criterion 2: logout" do
    for logout <- ["auto", "local"] do
      @logout logout

      test "logout #{inspect(logout)} is accepted", %{tmp_dir: dir} do
        assert load(oidc_table(dir, %{"logout" => @logout})).logout == @logout
      end
    end

    for value <- ["Auto", "rp", "none", "", true, 1] do
      @value value

      test "logout #{inspect(value)} raises", %{tmp_dir: dir} do
        assert load_error(oidc_table(dir, %{"logout" => @value})) =~ "logout"
      end
    end
  end

  describe "criterion 3: client_secret_file" do
    test "a good file gives a 0-arity function with the secret", %{tmp_dir: dir} do
      config = load(oidc_table(dir))

      assert is_function(config.client_secret, 0)
      assert config.client_secret.() == @client_secret
    end

    test "a trailing newline is not part of the secret", %{tmp_dir: dir} do
      path = secret_file(dir, @client_secret <> "\n")
      config = load(Map.put(oidc_table(dir), "client_secret_file", path))

      assert config.client_secret.() == @client_secret
    end

    test "a symlink to a readable regular file is accepted", %{tmp_dir: dir} do
      target = Path.join(dir, "real_secret")
      File.write!(target, @client_secret)
      link = Path.join(dir, "secret_link")
      File.ln_s!(target, link)

      config = load(Map.put(oidc_table(dir), "client_secret_file", link))
      assert config.client_secret.() == @client_secret
    end

    test "a missing client_secret_file key raises", %{tmp_dir: dir} do
      assert load_error(Map.delete(oidc_table(dir), "client_secret_file")) =~
               "client_secret_file"
    end

    for {label, value} <- [{"an empty string", ""}, {"an integer", 1}, {"a list", ["/x"]}] do
      @value value

      test "a client_secret_file that is #{label} raises", %{tmp_dir: dir} do
        assert load_error(Map.put(oidc_table(dir), "client_secret_file", @value)) =~
                 "client_secret_file"
      end
    end

    test "a missing file raises", %{tmp_dir: dir} do
      path = Path.join(dir, "no-such-file")
      assert load_error(Map.put(oidc_table(dir), "client_secret_file", path)) =~ "client_secret"
    end

    for {label, content} <- [{"an empty file", ""}, {"a whitespace-only file", " \n\t \r\n"}] do
      @content content

      test "#{label} raises", %{tmp_dir: dir} do
        path = secret_file(dir, @content, "bad_secret")
        assert load_error(Map.put(oidc_table(dir), "client_secret_file", path)) =~ "client_secret"
      end
    end

    test "a directory raises", %{tmp_dir: dir} do
      path = Path.join(dir, "secret_dir")
      File.mkdir_p!(path)
      assert load_error(Map.put(oidc_table(dir), "client_secret_file", path)) =~ "client_secret"
    end

    test "a broken symlink raises", %{tmp_dir: dir} do
      link = Path.join(dir, "broken_link")
      File.ln_s!(Path.join(dir, "no-such-target"), link)
      assert load_error(Map.put(oidc_table(dir), "client_secret_file", link)) =~ "client_secret"
    end

    test "an unreadable file raises; the message has no secret", %{tmp_dir: dir} do
      path = unreadable_secret(dir)
      message = load_error(Map.put(oidc_table(dir), "client_secret_file", path))

      assert message =~ "client_secret"
      refute message =~ @client_secret
    end

    test "the secret is not in inspect or ~p output of the config", %{tmp_dir: dir} do
      config = load(oidc_table(dir))

      refute inspect(config, limit: :infinity, printable_limit: :infinity) =~ @client_secret

      refute ~c"~p" |> :io_lib.format([config]) |> IO.chardata_to_string() =~ @client_secret
      refute ~c"~w" |> :io_lib.format([config]) |> IO.chardata_to_string() =~ @client_secret
    end

    test "the secret is not in the error message when another value is bad",
         %{tmp_dir: dir} do
      oidc =
        oidc_table(dir, %{
          "client_id" => "",
          "scopes" => ["profile"],
          "groups_source" => "x",
          "logout" => "x"
        })

      message = load_error(oidc)

      assert message =~ "client_id"
      assert message =~ "scopes"
      refute message =~ @client_secret
    end

    test "the secret is not in a log line of load!/2 (success and failure)",
         %{tmp_dir: dir} do
      log =
        with_debug_log(fn ->
          load(oidc_table(dir))
          load_error(oidc_table(dir, %{"client_id" => ""}))
          load_error(oidc_table(dir), loopback_url("lens.example.org", 4000))
        end)

      refute log =~ @client_secret
    end

    test "the secret is not in the message of a redirect URI error", %{tmp_dir: dir} do
      message = load_error(insecure(dir), loopback_url("127.0.0.2", 4000))
      refute message =~ @client_secret
    end
  end

  describe "criterion 4: the redirect URI from the endpoint url" do
    test "the prod url gives https://<host>/auth/callback", %{tmp_dir: dir} do
      assert load(oidc_table(dir)).redirect_uri == "https://lens.example.org/auth/callback"
    end

    test "an https url is accepted also with the key true", %{tmp_dir: dir} do
      config = load(insecure(dir, @https_issuer))
      assert config.redirect_uri == "https://lens.example.org/auth/callback"
    end

    for {host, port} <- [{"localhost", 4000}, {"127.0.0.1", 4000}, {"localhost", 4002}] do
      @host host
      @port port

      test "http://#{host}:#{port}/auth/callback is accepted with the key true",
           %{tmp_dir: dir} do
        config = load(insecure(dir), loopback_url(@host, @port))
        assert config.redirect_uri == "http://#{@host}:#{@port}/auth/callback"
      end

      test "http://#{host}:#{port}/auth/callback raises with the key false", %{tmp_dir: dir} do
        oidc = oidc_table(dir, %{"insecure_http_issuer" => false})
        assert load_error(oidc, loopback_url(@host, @port)) =~ "redirect"
      end

      test "http://#{host}:#{port}/auth/callback raises with the key absent", %{tmp_dir: dir} do
        assert load_error(oidc_table(dir), loopback_url(@host, @port)) =~ "redirect"
      end
    end

    test "the loopback exception follows the key, not the issuer scheme", %{tmp_dir: dir} do
      config = load(insecure(dir, @https_issuer), loopback_url("localhost", 4000))
      assert config.redirect_uri == "http://localhost:4000/auth/callback"
    end

    for {label, host} <- [
          {"another host", "lens.example.org"},
          {"[::1]", "[::1]"},
          {"::1", "::1"},
          {"127.0.0.2", "127.0.0.2"},
          {"0.0.0.0", "0.0.0.0"},
          {"a host that starts with localhost", "localhost.example.org"},
          {"a host that ends with localhost", "evil-localhost"},
          {"a host that starts with 127.0.0.1", "127.0.0.1.example.org"}
        ] do
      @host host

      test "an http redirect URI with #{label} raises with the key true", %{tmp_dir: dir} do
        assert load_error(insecure(dir), loopback_url(@host, 4000)) =~ "redirect"
      end
    end

    for path <- ["/lens", "/auth"] do
      @path path

      test "an http loopback url with the path #{path} raises with the key true",
           %{tmp_dir: dir} do
        url = loopback_url("localhost", 4000) ++ [path: @path]
        assert load_error(insecure(dir), url) =~ "redirect"
      end
    end

    # OWNER decision (3), 2026-12-11: an https redirect URI with a port other
    # than 443 or with a URL path is allowed. Startup does not stop.
    test "an https url with a port other than 443 loads", %{tmp_dir: dir} do
      url = [scheme: "https", host: "lens.example.org", port: 8443]
      config = load(oidc_table(dir), url)
      assert config.redirect_uri == "https://lens.example.org:8443/auth/callback"
    end

    test "an https url with the port 443 has no port in the redirect URI", %{tmp_dir: dir} do
      url = [scheme: "https", host: "lens.example.org", port: 443, path: "/"]
      assert load(oidc_table(dir), url).redirect_uri == "https://lens.example.org/auth/callback"
    end

    test "an https url with a path gives a redirect URI with that path", %{tmp_dir: dir} do
      url = @prod_url ++ [path: "/lens"]
      config = load(oidc_table(dir), url)
      assert config.redirect_uri == "https://lens.example.org/lens/auth/callback"
    end

    test "an https url with a port and a path loads", %{tmp_dir: dir} do
      url = [scheme: "https", host: "lens.example.org", port: 8443, path: "/lens"]
      config = load(oidc_table(dir), url)
      assert config.redirect_uri == "https://lens.example.org:8443/lens/auth/callback"
    end

    test "an https url with a port or a path loads also with the key true", %{tmp_dir: dir} do
      url = [scheme: "https", host: "lens.example.org", port: 8443, path: "/lens"]
      config = load(insecure(dir, @https_issuer), url)
      assert config.redirect_uri == "https://lens.example.org:8443/lens/auth/callback"
    end

    test "an https redirect URI with a port or a path adds no check_origin entry",
         %{tmp_dir: dir} do
      url = [scheme: "https", host: "lens.example.org", port: 8443, path: "/lens"]
      config = load(insecure(dir, @https_issuer), url)
      assert Oidc.check_origin(@toml_origins, config) == @toml_origins
    end
  end

  describe "criterion 5: check_origin" do
    test "the key false and an https redirect URI give the TOML list", %{tmp_dir: dir} do
      config = load(oidc_table(dir, %{"insecure_http_issuer" => false}))
      assert Oidc.check_origin(@toml_origins, config) == @toml_origins
    end

    test "the key absent and an https redirect URI give the TOML list", %{tmp_dir: dir} do
      assert Oidc.check_origin(@toml_origins, load(oidc_table(dir))) == @toml_origins
    end

    test "the key true and an https redirect URI give the TOML list", %{tmp_dir: dir} do
      config = load(insecure(dir))
      assert Oidc.check_origin(@toml_origins, config) == @toml_origins
    end

    for {host, port} <- [{"localhost", 4000}, {"127.0.0.1", 4000}, {"localhost", 4002}] do
      @host host
      @port port

      test "the key true and http://#{host}:#{port} add only that exact origin",
           %{tmp_dir: dir} do
        config = load(insecure(dir), loopback_url(@host, @port))
        result = Oidc.check_origin(@toml_origins, config)

        expected = "http://#{@host}:#{@port}"
        assert Enum.sort(result) == Enum.sort(@toml_origins ++ [expected])
        assert Enum.filter(result, &String.starts_with?(&1, "http://")) == [expected]
      end
    end

    test "the other loopback host is not added (localhost)", %{tmp_dir: dir} do
      config = load(insecure(dir), loopback_url("localhost", 4000))
      result = Oidc.check_origin(@toml_origins, config)

      refute Enum.any?(result, &String.contains?(&1, "127.0.0.1"))
      refute Enum.any?(result, &String.contains?(&1, "[::1]"))
    end

    test "the other loopback host is not added (127.0.0.1)", %{tmp_dir: dir} do
      config = load(insecure(dir), loopback_url("127.0.0.1", 4000))
      result = Oidc.check_origin(@toml_origins, config)

      refute Enum.any?(result, &String.contains?(&1, "localhost"))
    end

    test "the added origin has no wildcard and no path", %{tmp_dir: dir} do
      config = load(insecure(dir), loopback_url("localhost", 4000))

      for origin <- Oidc.check_origin(@toml_origins, config) do
        refute origin =~ "*"
        refute origin =~ "/auth"
        refute String.ends_with?(origin, "/")
      end
    end

    test "an http loopback redirect URI with the key false adds nothing", %{tmp_dir: dir} do
      config =
        oidc_table(dir)
        |> load()
        |> Map.put(:redirect_uri, "http://localhost:4000/auth/callback")
        |> Map.put(:insecure_http_issuer, false)

      assert Oidc.check_origin(@toml_origins, config) == @toml_origins
    end
  end

  describe "criterion 6: prod runtime.exs" do
    defp write_prod(dir, oidc_lines) do
      secrets = Path.join(dir, "secrets")
      File.mkdir_p!(secrets)
      File.write!(Path.join(secrets, "secret_key_base"), @secret_key_base)
      File.write!(Path.join(secrets, "signing_salt"), @signing_salt)
      File.write!(Path.join(secrets, "encryption_salt"), @encryption_salt)
      File.write!(Path.join(secrets, "mqtt_password"), @mqtt_password)
      secret_path = Path.join(secrets, "oidc_client_secret")
      File.write!(secret_path, @client_secret <> "\n")

      toml = """
      public_host = "lens.example.org"
      check_origin = ["https://lens.example.org", "https://lens-alt.example.org"]

      [oidc]
      #{String.replace(oidc_lines, "@SECRET_FILE@", secret_path)}

      [broker]
      host = "broker.example.org"
      username = "mqtt-lens"
      """

      path = Path.join(dir, "mqtt-lens.toml")
      File.write!(path, toml)
      {path, secrets}
    end

    defp read_prod_runtime({config_path, secrets_dir}) do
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

    @full_oidc """
    issuer = "https://id.example.org/realms/lens"
    client_id = "mqtt-lens"
    client_secret_file = "@SECRET_FILE@"
    scopes = ["openid", "groups"]
    groups_source = "userinfo"
    logout = "local"
    """

    test "the checked OIDC config is in :mqtt_lens, :oidc", %{tmp_dir: dir} do
      config = dir |> write_prod(@full_oidc) |> read_prod_runtime()
      oidc = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:oidc)

      assert oidc.issuer == "https://id.example.org/realms/lens"
      assert oidc.client_id == "mqtt-lens"
      assert oidc.scopes == ["openid", "groups"]
      assert oidc.groups_claim == "groups"
      assert oidc.groups_source == "userinfo"
      assert oidc.logout == "local"
      assert oidc.insecure_http_issuer == false
      assert oidc.redirect_uri == "https://lens.example.org/auth/callback"
      assert is_function(oidc.client_secret, 0)
      assert oidc.client_secret.() == @client_secret
      refute inspect(oidc, limit: :infinity, printable_limit: :infinity) =~ @client_secret
    end

    test "the endpoint check_origin is the checked TOML list", %{tmp_dir: dir} do
      config = dir |> write_prod(@full_oidc) |> read_prod_runtime()
      endpoint = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(MqttLensWeb.Endpoint)

      assert endpoint[:check_origin] == @toml_origins
    end

    test "the key true with an http issuer adds no http origin in prod", %{tmp_dir: dir} do
      oidc_lines = """
      issuer = "http://localhost:8080/realms/lens"
      client_id = "mqtt-lens"
      client_secret_file = "@SECRET_FILE@"
      insecure_http_issuer = true
      """

      config = dir |> write_prod(oidc_lines) |> read_prod_runtime()
      endpoint = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(MqttLensWeb.Endpoint)
      oidc = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:oidc)

      assert endpoint[:check_origin] == @toml_origins
      assert oidc.redirect_uri == "https://lens.example.org/auth/callback"
    end

    test "a missing client_id stops prod startup", %{tmp_dir: dir} do
      oidc_lines = """
      issuer = "https://id.example.org/realms/lens"
      client_secret_file = "@SECRET_FILE@"
      """

      error =
        assert_raise Config.Error, fn -> dir |> write_prod(oidc_lines) |> read_prod_runtime() end

      message = Exception.message(error)
      assert message =~ "client_id"
      refute message =~ ~r/unknown setting oidc/
    end

    test "a missing client secret file stops prod startup", %{tmp_dir: dir} do
      oidc_lines = """
      issuer = "https://id.example.org/realms/lens"
      client_id = "mqtt-lens"
      client_secret_file = "#{Path.join(dir, "no-such-secret")}"
      """

      error =
        assert_raise Config.Error, fn -> dir |> write_prod(oidc_lines) |> read_prod_runtime() end

      message = Exception.message(error)
      assert message =~ "client_secret"
      # The key is known; the file is the problem.
      refute message =~ ~r/unknown setting oidc/
    end
  end

  describe "image fixture" do
    test "the image fixture has a valid [oidc] table and client secret file" do
      settings = Config.read_settings!(Path.join(@image_fixtures, "mqtt-lens.toml"))
      oidc = settings["oidc"]

      assert oidc["client_id"] |> is_binary()
      assert oidc["client_secret_file"] == "/run/secrets/mqtt-lens/oidc_client_secret"
      refute Map.has_key?(oidc, "insecure_http_issuer")

      local_secret = Path.join([@image_fixtures, "secrets", "oidc_client_secret"])
      local = put_in(settings, ["oidc", "client_secret_file"], local_secret)
      url = [scheme: "https", host: settings["public_host"], port: 443]

      config = Oidc.load!(local, url)
      assert config.client_secret.() != ""
      assert config.redirect_uri == "https://#{settings["public_host"]}/auth/callback"
    end
  end
end
