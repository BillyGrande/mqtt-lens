defmodule MqttLens.Integration.AuthKeycloakFixtures do
  @moduledoc false
  # The files of the Keycloak setup, for the two test modules below.

  alias MqttLens.Config
  alias MqttLens.Config.Oidc, as: OidcConfig

  @root Path.expand("../..", __DIR__)
  @support Path.join(@root, "test/support/integration")

  def read!(path), do: @root |> Path.join(path) |> File.read!()

  # -- realm of deploy/keycloak ----------------------------------------------

  def realm, do: "deploy/keycloak/realm-example.json" |> read!() |> Jason.decode!()

  def client do
    [client] = Enum.filter(realm()["clients"], &(&1["clientId"] == "mqtt-lens"))
    client
  end

  def user(name), do: Enum.find(realm()["users"], &(&1["username"] == name))

  # The fake password of a user in the realm file.
  def password(name) do
    case user(name) do
      %{"credentials" => [%{"type" => "password", "value" => value}]} -> value
      _ -> raise "the test realm has no user #{name} with one password"
    end
  end

  # -- config of the app -----------------------------------------------------

  def secrets_dir, do: Path.join(@support, "secrets")
  def settings, do: Config.read_settings!(Path.join(@support, "mqtt-lens.toml"))

  # The app env, made in the same way as config/runtime.exs makes it in prod:
  # the same loaders and the `url` of the endpoint config.
  def app_env do
    settings = settings()
    app_config = Config.load!(settings, secrets_dir())
    url = Application.fetch_env!(:mqtt_lens, MqttLensWeb.Endpoint)[:url]

    [
      oidc: OidcConfig.load!(settings, url),
      oidc_origin: app_config.issuer_origin,
      oidc_insecure_http_issuer: app_config.insecure_http_issuer,
      roles: app_config.roles,
      trusted_proxies: app_config.trusted_proxies
    ]
  end
end

defmodule MqttLens.Integration.AuthKeycloakSetupTest do
  @moduledoc """
  The setup of the Keycloak tests (ml-afc.10, criteria 1, 2, 3, 9 and 10). These
  tests need no Docker, so they run in `make check`.

  Specs: architecture/testing.md ("Full login test"), features/oidc-login.md
  ("Redirect URI and post-logout URI of the app", the two test exceptions,
  "Reference setup: Keycloak").

  The contract for the setup files:

    * `scripts/ci/integration.sh` runs `mix test --only integration` after
      `up -d --wait`.
    * The realm file has the user `no-role-user` with one fake password and no
      group. All fake passwords start with "not-a-real-password".
    * The client secret of the realm is the content of
      `test/support/integration/secrets/oidc_client_secret`.
  """
  use ExUnit.Case, async: true

  import MqttLens.Integration.AuthKeycloakFixtures

  alias MqttLens.Config.Error, as: ConfigError
  alias MqttLens.Config.Oidc, as: OidcConfig
  alias MqttLens.Integration.KeycloakClient

  @redirect_uri "http://localhost:4000/auth/callback"
  @logged_out_uri "http://localhost:4000/auth/logged-out"

  describe "make integration (criterion 1)" do
    test "runs the :integration tests after the health checks" do
      lines =
        "scripts/ci/integration.sh" |> read!() |> String.split("\n") |> Enum.map(&String.trim/1)

      up = Enum.find_index(lines, &(&1 =~ ~r/ up -d --wait /))
      run = Enum.find_index(lines, &(&1 == "mix test --only integration"))

      assert up, "integration.sh does not wait for the health checks"
      assert run, "integration.sh does not run: mix test --only integration"
      assert run > up
    end

    test "make check excludes the :integration tag" do
      assert :integration in Keyword.fetch!(ExUnit.configuration(), :exclude)
    end
  end

  describe "the test realm (criterion 2)" do
    test "dev-user is in a group with a role" do
      assert user("dev-user")["groups"] == ["/mqtt-lens/dev"]
      assert "/mqtt-lens/dev" in Enum.flat_map(app_env()[:roles], & &1.groups)
    end

    test "no-role-user is enabled, has a fake password and no group" do
      user = user("no-role-user")

      assert user, "the realm has no user no-role-user"
      assert user["enabled"] == true
      assert Map.get(user, "groups", []) == []
      assert password("no-role-user") =~ ~r/\Anot-a-real-password/
    end

    test "the client is confidential, standard flow only, PKCE S256" do
      client = client()

      assert client["publicClient"] == false
      assert client["clientAuthenticatorType"] == "client-secret"
      assert client["standardFlowEnabled"] == true
      assert client["implicitFlowEnabled"] == false
      assert client["directAccessGrantsEnabled"] == false
      assert client["serviceAccountsEnabled"] == false
      assert client["attributes"]["pkce.code.challenge.method"] == "S256"
    end

    test "the client has exactly the redirect URI and the post-logout URI of the app" do
      assert client()["redirectUris"] == [@redirect_uri]
      assert client()["attributes"]["post.logout.redirect.uris"] == @logged_out_uri
    end

    test "the client secret is the secret of the test config" do
      assert client()["secret"] == app_env()[:oidc].client_secret.()
    end
  end

  describe "the test config (criterion 3)" do
    test "goes through the checks of MqttLens.Config and MqttLens.Config.Oidc" do
      env = app_env()

      assert env[:oidc].issuer == "http://localhost:8080/realms/example"
      assert env[:oidc].insecure_http_issuer == true
      assert env[:oidc].redirect_uri == @redirect_uri
      assert env[:oidc].logout == "auto"
      assert env[:oidc_insecure_http_issuer] == true
    end

    test "is refused when insecure_http_issuer is not set" do
      settings = update_in(settings(), ["oidc"], &Map.delete(&1, "insecure_http_issuer"))
      url = [scheme: "http", host: "localhost", port: 4000]

      assert_raise ConfigError, ~r/issuer/, fn ->
        OidcConfig.load!(settings, url)
      end
    end

    # The coverage gate needs 100% for MqttLens.Config.Oidc (criterion 10).
    test "settings that are not a table are refused" do
      assert_raise ConfigError, ~r/settings must be a table/, fn ->
        OidcConfig.load!([], scheme: "http", host: "localhost", port: 4000)
      end
    end
  end

  describe "the cookie map of the test client (criterion 9)" do
    test "sends all cookies, also Secure cookies, over http://localhost" do
      client =
        KeycloakClient.new("http://localhost:8080/realms/example")
        |> KeycloakClient.put_cookies([
          {"set-cookie", "A=one==;Version=1;Path=/realms/example/;Secure;HttpOnly;SameSite=None"},
          {"content-type", "text/html"},
          {"set-cookie", "B=two; Path=/"}
        ])

      assert client.cookies["A"].secure
      refute client.cookies["B"].secure

      assert client |> KeycloakClient.cookie_header() |> String.split("; ") == [
               "A=one==",
               "B=two"
             ]
    end

    test "replaces and deletes a cookie" do
      client =
        KeycloakClient.new("http://localhost:8080/")
        |> KeycloakClient.put_cookies([{"set-cookie", "A=1"}, {"set-cookie", "B=1"}])
        |> KeycloakClient.put_cookies([{"set-cookie", "A=2"}, {"set-cookie", "B=;Max-Age=0"}])

      assert KeycloakClient.cookie_header(client) == "A=2"
    end

    test "sends no request to an other origin" do
      client = KeycloakClient.new("http://localhost:8080/")

      assert_raise ArgumentError, ~r/not on/, fn ->
        KeycloakClient.get(client, "http://localhost:4000/auth/callback")
      end
    end
  end
end

defmodule MqttLens.Integration.AuthKeycloakTest do
  @moduledoc """
  The Auth tests against the real Keycloak (ml-afc.10, criteria 3 to 9; owner
  decision D8). `scripts/ci/integration.sh` starts Keycloak from
  `deploy/docker-compose.yml` and runs `mix test --only integration`.

  Specs: architecture/testing.md ("Full login test"), features/oidc-login.md
  ("Login flow", the two test exceptions), features/sessions.md,
  features/routes.md.

    * App side: `Phoenix.ConnTest` and `Phoenix.LiveViewTest` in the test
      process. `recycle/1` carries the app cookies.
    * Keycloak side: `MqttLens.Integration.KeycloakClient` (`:httpc`).
    * The application restarts with the env that config/runtime.exs would
      make, so the application itself starts the provider worker and logs the
      `INSECURE:` warning. The back-channel calls go to Keycloak.
    * `/auth/*` has a rate limit per client IP (burst 5, 10 per minute). There
      is no bypass: each test is one new client with its own address
      (`MqttLensWeb.ConnCase.build_conn/0`) and sends at most 5 `/auth/*`
      requests with it.

  Idle and absolute expiry have their own unit tests with an injected clock.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import MqttLens.Integration.AuthKeycloakFixtures, only: [app_env: 0, password: 1]
  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Integration.KeycloakClient
  alias MqttLens.TestApp

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 120_000

  @session_cookie "__Host-mlens"
  @flow_cookie "__Host-mlens-flow"
  @keycloak "http://localhost:8080/realms/example/protocol/openid-connect"
  @callback_uri "http://localhost:4000/auth/callback"
  @logged_out_uri "http://localhost:4000/auth/logged-out"

  setup_all do
    env = app_env()

    {old, log} = with_log(fn -> TestApp.restart_app(env) end)
    on_exit(fn -> TestApp.restore_app(old) end)

    wait_ready()
    %{startup_log: log}
  end

  setup do
    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)

    %{keycloak: KeycloakClient.new(@keycloak)}
  end

  defp wait_ready(tries \\ 300) do
    cond do
      Oidc.ready?() ->
        :ok

      tries == 0 ->
        flunk("the provider worker did not become ready with Keycloak on #{@keycloak}")

      true ->
        Process.sleep(100)
        wait_ready(tries - 1)
    end
  end

  # -- flow helpers -----------------------------------------------------------

  defp location(conn) do
    assert conn.status in [302, 303], "expected a redirect, got #{conn.status}"
    assert [location] = get_resp_header(conn, "location")
    location
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query || "")

  # GET /auth/login, then the Keycloak login form with the credentials.
  # Returns the app conn (it has the flow cookie), the callback URL that
  # Keycloak redirects to, and the Keycloak client.
  defp authenticate(conn, keycloak, username) do
    conn = get(conn, "/auth/login")

    {response, keycloak} =
      KeycloakClient.log_in(keycloak, location(conn), username, password(username))

    assert response.status == 302, "Keycloak refused the credentials of #{username}"
    callback_url = KeycloakClient.header(response, "location")

    assert String.starts_with?(callback_url, @callback_uri <> "?")
    assert %{"code" => _, "state" => _} = query(callback_url)

    {conn, callback_url, keycloak}
  end

  # The full login. Returns the conn of the callback response.
  defp log_in(conn, keycloak, username) do
    {conn, callback_url, keycloak} = authenticate(conn, keycloak, username)
    {get(conn, callback_url), keycloak}
  end

  defp session_count,
    do: Sessions |> :sys.get_state() |> Map.fetch!(:sessions) |> :ets.info(:size)

  defp session_token(conn),
    do: conn |> get_session() |> Map.get(token_key("probe-token-for-the-key-name"))

  defp assert_host_cookie(conn, name) do
    headers = get_resp_header(conn, "set-cookie")
    assert [header] = Enum.filter(headers, &String.starts_with?(&1, name <> "="))
    [_pair | attrs] = header |> String.split(";") |> Enum.map(&String.trim/1)
    attrs = Enum.map(attrs, &String.downcase/1)

    assert "secure" in attrs
    assert "httponly" in attrs
    assert "path=/" in attrs
    assert "samesite=lax" in attrs
    refute Enum.any?(attrs, &String.starts_with?(&1, "domain"))
  end

  # Sends the logout form of the page as a browser does, with the CSRF check.
  defp submit_logout(page) do
    form = page |> html_response(200) |> LazyHTML.from_document()

    fields =
      for input <- LazyHTML.query(form, "form[action='/auth/logout'] input[name]"), into: %{} do
        [name] = LazyHTML.attribute(input, "name")
        {name, input |> LazyHTML.attribute("value") |> List.first()}
      end

    assert %{"_method" => "delete", "_csrf_token" => _} = fields

    page
    |> recycle()
    |> put_private(:plug_skip_csrf_protection, false)
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post("/auth/logout", URI.encode_query(fields))
  end

  # -- criterion 3 ------------------------------------------------------------

  test "the application logs the INSECURE: warning at startup", ctx do
    assert [line] =
             ctx.startup_log |> String.split("\n") |> Enum.filter(&(&1 =~ "INSECURE:"))

    assert line =~ "[error]"
    assert line =~ "insecure_http_issuer"
  end

  # -- criteria 4 and 9 -------------------------------------------------------

  test "full login: the Keycloak form, the callback, \"/\" and TopicsLive with the user", ctx do
    login = get(ctx.conn, "/auth/login")
    authorization_url = location(login)

    assert String.starts_with?(authorization_url, @keycloak <> "/auth?")

    assert %{
             "response_type" => "code",
             "client_id" => "mqtt-lens",
             "redirect_uri" => @callback_uri,
             "code_challenge_method" => "S256"
           } = query(authorization_url)

    assert_host_cookie(login, @flow_cookie)

    {response, keycloak} =
      KeycloakClient.log_in(
        ctx.keycloak,
        authorization_url,
        "dev-user",
        password("dev-user")
      )

    # The client sent all cookies of the login page with the form. Keycloak
    # sets Secure cookies here, and the URL is http://localhost.
    assert "AUTH_SESSION_ID" in response.sent_cookies
    assert keycloak.cookies["AUTH_SESSION_ID"].secure
    assert response.status == 302

    callback = get(login, KeycloakClient.header(response, "location"))

    assert location(callback) == "/"
    assert_host_cookie(callback, @session_cookie)

    assert {:ok, session} = callback |> session_token() |> Sessions.lookup()
    assert session.email == "dev-user@example.invalid"
    assert session.roles == ["dev-read"]

    assert {:ok, view, _html} = live(callback, "/")
    assert view.module == MqttLensWeb.TopicsLive

    assert %{
             email: "dev-user@example.invalid",
             name: "Dev Example",
             roles: ["dev-read"],
             sub: sub
           } = :sys.get_state(view.pid).socket.assigns.current_user

    assert sub == session.sub
    assert is_binary(sub) and sub != ""
  end

  test "a wrong password gives no callback", ctx do
    login = get(ctx.conn, "/auth/login")

    {response, _keycloak} =
      KeycloakClient.log_in(ctx.keycloak, location(login), "dev-user", "not-the-password")

    assert KeycloakClient.login_form?(response)
    assert KeycloakClient.header(response, "location") == nil
  end

  # -- criterion 5 ------------------------------------------------------------

  test "a user with no role gets the 403 page and no session", ctx do
    before = session_count()
    {login, callback_url, _keycloak} = authenticate(ctx.conn, ctx.keycloak, "no-role-user")

    {conn, log} = with_log(fn -> get(login, callback_url) end)

    assert html_response(conn, 403)
    assert log =~ "login_denied"
    assert log =~ "reason=no_role"
    assert session_count() == before
    assert session_token(conn) == nil

    # The cookies of the response give no access.
    assert conn |> get("/") |> location() == "/login"
  end

  # -- criterion 6 ------------------------------------------------------------

  test "the same callback URL a second time gives 400", ctx do
    {login, callback_url, _keycloak} = authenticate(ctx.conn, ctx.keycloak, "dev-user")

    first = get(login, callback_url)
    assert location(first) == "/"
    count = session_count()

    # The same browser: the first response deleted the flow cookie.
    assert first |> get(callback_url) |> response(400)

    # The flow cookie of the first request again: the flow is used up.
    assert login.resp_cookies[@flow_cookie].value != ""
    assert login |> get(callback_url) |> response(400)

    assert session_count() == count
  end

  test "a callback with a wrong state gives 400 and uses up the flow", ctx do
    before = session_count()
    {login, callback_url, _keycloak} = authenticate(ctx.conn, ctx.keycloak, "dev-user")
    params = query(callback_url)
    wrong = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    wrong_url = @callback_uri <> "?" <> URI.encode_query(%{params | "state" => wrong})

    {conn, log} = with_log(fn -> get(login, wrong_url) end)

    assert response(conn, 400)
    assert log =~ "login_failed"
    assert session_token(conn) == nil

    # The correct URL with the same flow cookie does not work after that.
    assert login |> get(callback_url) |> response(400)
    assert session_count() == before
  end

  # -- criterion 7 ------------------------------------------------------------

  test "logout goes to Keycloak, closes the LiveView and ends both sessions", ctx do
    {callback, keycloak} = log_in(ctx.conn, ctx.keycloak, "dev-user")
    token = session_token(callback)
    assert {:ok, session} = Sessions.lookup(token)

    page = get(callback, "/")
    {:ok, view, _html} = live(page)
    ref = Process.monitor(view.pid)

    logout = submit_logout(page)
    logout_url = location(logout)

    assert String.starts_with?(logout_url, @keycloak <> "/logout?")
    assert query(logout_url)["id_token_hint"] == session.id_token
    assert query(logout_url)["post_logout_redirect_uri"] == @logged_out_uri

    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
    assert {:error, _reason} = Sessions.lookup(token)

    # Keycloak accepts the hint and the post-logout URI: no confirm page.
    {response, keycloak} = KeycloakClient.get(keycloak, logout_url)
    assert response.status == 302, "Keycloak refused the logout request"
    assert KeycloakClient.header(response, "location") == @logged_out_uri

    logged_out = get(logout, @logged_out_uri)
    assert html_response(logged_out, 200) =~ "session has ended"

    # The Keycloak session is gone: a new login shows the form again.
    {page, _keycloak} =
      KeycloakClient.get(keycloak, logged_out |> get("/auth/login") |> location())

    assert KeycloakClient.login_form?(page)
  end

  # -- criterion 8 ------------------------------------------------------------

  test "a LiveView socket connect with no session fails", ctx do
    assert {:error, {:redirect, %{to: "/login"}}} = live(ctx.conn, "/")

    {callback, _keycloak} = log_in(ctx.conn, ctx.keycloak, "dev-user")
    page = get(callback, "/")
    assert html_response(page, 200)

    # The page is valid, but the socket has no session cookie.
    no_cookie = put_private(page, :plug_session, %{})
    assert {:error, {:redirect, %{to: "/login"}}} = live(no_cookie)

    # With the cookie, the connect works. After the end of the session, it fails.
    assert {:ok, _view, _html} = live(page)
    :ok = callback |> session_token() |> Sessions.delete()
    assert {:error, {:redirect, %{to: "/login"}}} = live(page)
  end
end
