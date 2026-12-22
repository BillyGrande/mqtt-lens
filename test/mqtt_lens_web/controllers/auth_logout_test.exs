defmodule MqttLensWeb.AuthLogoutTest do
  @moduledoc """
  `DELETE /auth/logout` and `GET /auth/logged-out` (ml-afc.9).

  Specs: features/oidc-login.md ("Login flow" step 3, "Redirect URI and
  post-logout URI of the app", the `logout` key), features/routes.md (route
  table, "Local logout page"), features/sessions.md ("Socket lifetime (T12)"),
  features/web-security.md (response headers, form-action, T9),
  architecture/observability.md (event `logout`, never-logged values).

  The contract that these tests use:

    * The controller reads the checked OIDC config from the app env key
      `:oidc` (the map of `MqttLens.Config.Oidc.load!/2`), as for login. The
      app base URL is the base of `redirect_uri` in this map. Thus
      `post_logout_redirect_uri` is `redirect_uri` with `/auth/logged-out` in
      place of `/auth/callback`.
    * The provider worker is `MqttLens.Auth.Oidc` with its default name.
    * With no valid session, the redirect goes to "/login" (the current spec;
      owner decision D5), not to "/auth/login" (the older task text).
    * `logout = "auto"` with a provider that is not ready has no known
      `end_session_endpoint`: the logout is local. The session is deleted.
    * `id_token_hint` and `post_logout_redirect_uri` are necessary in the
      RP-initiated logout request. `client_id` is permitted (oidcc adds it).
      No other parameter is permitted.
    * The page `/auth/logged-out` is byte-identical for each request. Thus it
      cannot have the CSRF meta tag of the root layout.
    * The log event has `:logout` in the metadata key `:event`, or its text
      starts with "logout". The text "/auth/logout" of a request log line does
      not count.

  `Phoenix.ConnTest` switches the CSRF check off. `browser/1` switches it on.

  Not async: the tests change app env keys, replace `Auth.Sessions`, start the
  worker under its default name, set the Logger level to `:info` (the prod
  level) and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir
  @moduletag :capture_log

  @session_cookie "__Host-mlens"
  @flow_cookie "__Host-mlens-flow"
  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @post_logout_uri "https://mqtt-lens.example.org/auth/logged-out"
  @id_token "eyJhbGciOiJSUzI1NiJ9.logout-test-payload.logout-test-signature"
  @page_text "Your mqtt-lens session has ended. " <>
               "Your session at the identity provider can still be active."

  # -- setup ------------------------------------------------------------------

  # Tags:
  #   logout: "local"      - the [oidc] key `logout` (default: key absent = "auto")
  #   end_session: value   - end_session_endpoint of discovery (nil = absent)
  #   endpoint_url: list   - the endpoint `url` for MqttLens.Config.Oidc.load!/2
  #   no_worker: true      - do not start the provider worker
  setup ctx do
    keep_env([:oidc, :roles])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)

    fp = FakeProvider.start!()

    case Map.fetch(ctx, :end_session) do
      {:ok, nil} -> FakeProvider.put_discovery(fp, &Map.delete(&1, "end_session_endpoint"))
      {:ok, url} -> FakeProvider.put_discovery(fp, &Map.put(&1, "end_session_endpoint", url))
      :error -> :ok
    end

    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    clock = start_test_sessions()

    unless ctx[:no_worker] do
      start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
      wait_ready()
    end

    attach_log_probe()

    %{fp: fp, clock: clock}
  end

  defp keep_env(keys) do
    old = for key <- keys, do: {key, Application.fetch_env(:mqtt_lens, key)}
    on_exit(fn -> Enum.each(old, &restore_env/1) end)
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:mqtt_lens, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:mqtt_lens, key)

  defp oidc_config(ctx, fp) do
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, fp.client_secret <> "\n")

    table = %{
      "issuer" => fp.issuer,
      "insecure_http_issuer" => true,
      "client_id" => fp.client_id,
      "client_secret_file" => secret_file
    }

    table = if ctx[:logout], do: Map.put(table, "logout", ctx.logout), else: table

    OidcConfig.load!(%{"oidc" => table}, ctx[:endpoint_url] || @endpoint_url)
  end

  defp wait_ready(tries \\ 500) do
    cond do
      Oidc.ready?() ->
        :ok

      tries == 0 ->
        flunk("the provider worker did not become ready")

      true ->
        Process.sleep(10)
        wait_ready(tries - 1)
    end
  end

  # -- browser helpers --------------------------------------------------------

  # The next request of the same browser (the cookies stay), with the CSRF
  # check on, as in prod.
  defp browser(conn) do
    conn
    |> recycle()
    |> put_private(:plug_skip_csrf_protection, false)
    |> put_req_header("accept", "text/html")
  end

  # A logged-in browser on "/". The CSRF token is the token of the page.
  defp open_app(extra \\ %{}) do
    token = create_session!(Map.merge(%{id_token: @id_token}, extra))
    page = token |> logged_in_conn() |> get("/")
    assert html_response(page, 200)
    %{token: token, page: page, csrf: csrf_token(page)}
  end

  defp csrf_token(page) do
    assert [csrf] =
             page.resp_body
             |> LazyHTML.from_document()
             |> LazyHTML.query("meta[name=csrf-token]")
             |> LazyHTML.attribute("content")

    csrf
  end

  defp logout(app, params \\ %{}) do
    app.page
    |> browser()
    |> delete("/auth/logout", Map.put(params, "_csrf_token", app.csrf))
  end

  defp redirect_location(conn) do
    assert conn.status in [302, 303], "expected a redirect, got #{conn.status}"
    assert [location] = get_resp_header(conn, "location")
    location
  end

  defp assert_local_logout(conn) do
    assert conn.status == 303
    assert get_resp_header(conn, "location") == ["/auth/logged-out"]
  end

  # Returns {endpoint URL with no query, query parameters}.
  defp rp_logout_request(conn) do
    uri = conn |> redirect_location() |> URI.parse()
    {URI.to_string(%{uri | query: nil}), URI.decode_query(uri.query || "")}
  end

  defp assert_session_gone(token), do: assert({:error, _} = Sessions.lookup(token))
  defp assert_session_stays(token), do: assert({:ok, _} = Sessions.lookup(token))

  defp session_cookie_header(conn) do
    assert [header] =
             conn
             |> get_resp_header("set-cookie")
             |> Enum.filter(&String.starts_with?(&1, @session_cookie <> "="))

    header
  end

  defp form_action(conn) do
    assert [csp] = get_resp_header(conn, "content-security-policy")

    assert ["form-action" | sources] =
             csp
             |> String.split(";")
             |> Enum.map(&String.split/1)
             |> Enum.find(&match?(["form-action" | _], &1))

    sources
  end

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_auth_logout_test_log_probe
    _ = :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  defp probe_events(acc \\ []) do
    receive do
      {:log_probe, event} -> probe_events([event | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp event_text(%{msg: msg}), do: inspect(msg, limit: :infinity, printable_limit: :infinity)

  defp event_dump(event),
    do: event_text(event) <> inspect(event, limit: :infinity, printable_limit: :infinity)

  defp logout_events(events) do
    Enum.filter(events, fn event ->
      Map.get(event.meta, :event) == :logout or event_text(event) =~ ~r/\Alogout\b/
    end)
  end

  # -- criterion 1 ------------------------------------------------------------

  describe "DELETE /auth/logout with a valid CSRF token (criterion 1)" do
    test "deletes the session in Auth.Sessions" do
      app = open_app()
      conn = logout(app)

      assert redirect_location(conn)
      assert_session_gone(app.token)
    end

    test "works as the browser form sends it (POST with _method=delete)" do
      app = open_app()

      conn =
        app.page
        |> browser()
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> post(
          "/auth/logout",
          URI.encode_query(%{"_method" => "delete", "_csrf_token" => app.csrf})
        )

      assert redirect_location(conn)
      assert_session_gone(app.token)
    end

    test "clears the session cookie with the attributes that __Host- needs" do
      conn = logout(open_app())

      [pair | attrs] = conn |> session_cookie_header() |> String.split(~r/;\s*/)
      attrs = Enum.map(attrs, &String.downcase/1)

      assert pair == @session_cookie <> "="
      assert "max-age=0" in attrs
      # A browser ignores a __Host- cookie without these.
      assert "secure" in attrs
      assert "path=/" in attrs
      refute Enum.any?(attrs, &String.starts_with?(&1, "domain"))
    end

    test "the browser is logged out after it, also with the old cookie" do
      app = open_app()
      conn = logout(app)

      assert conn |> browser() |> get("/") |> redirect_location() == "/login"
      assert app.page |> browser() |> get("/") |> redirect_location() == "/login"
    end

    test "closes all LiveViews of that session and no other LiveView" do
      app = open_app()
      # The same user in a second browser, thus a second session.
      other = open_app()

      {:ok, view_1, _html} = live(app.page)
      {:ok, view_2, _html} = app.page |> recycle() |> live("/")
      {:ok, other_view, _html} = live(other.page)

      ref_1 = Process.monitor(view_1.pid)
      ref_2 = Process.monitor(view_2.pid)
      other_ref = Process.monitor(other_view.pid)

      logout(app)

      assert_receive {:DOWN, ^ref_1, :process, _pid, _reason}, 1_000
      assert_receive {:DOWN, ^ref_2, :process, _pid, _reason}, 1_000
      refute_receive {:DOWN, ^other_ref, :process, _pid, _reason}, 200
      assert_session_stays(other.token)
    end

    test "logs the event logout one time, with no secret value" do
      app = open_app()
      _ = probe_events()

      logout(app)
      events = probe_events()

      assert [_event] = logout_events(events)

      "sessions:" <> token_hash = socket_id(app.token)
      dump = Enum.map_join(events, "\n", &event_dump/1)

      for {name, secret} <- [
            {"session token", app.token},
            {"session token hash", token_hash},
            {"id_token", @id_token},
            {"CSRF token", app.csrf}
          ] do
        refute dump =~ secret, "a log event has the #{name}"
      end
    end
  end

  # -- criterion 2 ------------------------------------------------------------

  describe "DELETE /auth/logout without a valid CSRF token (criterion 2)" do
    setup do
      %{app: open_app()}
    end

    defp assert_refused(app, fun) do
      _ = probe_events()
      {:ok, view, _html} = live(app.page)

      assert_error_sent 403, fn -> fun.(browser(app.page)) end

      assert_session_stays(app.token)
      assert render(view) =~ "Signed in as Alice"
      assert app.page |> browser() |> get("/") |> html_response(200)
      assert logout_events(probe_events()) == []
    end

    test "no token: refused, the session stays", %{app: app} do
      assert_refused(app, &delete(&1, "/auth/logout"))
    end

    test "a wrong token: refused, the session stays", %{app: app} do
      # Delete the token state of the last request first. Without this, the
      # new token is valid for the session of the app.
      Plug.CSRFProtection.delete_csrf_token()
      wrong = Plug.CSRFProtection.get_csrf_token()
      Plug.CSRFProtection.delete_csrf_token()

      assert_refused(app, &delete(&1, "/auth/logout", %{"_csrf_token" => wrong}))
    end

    test "the token of another session: refused, the session stays", %{app: app} do
      other = open_app(%{sub: "user-2"})

      assert_refused(app, &delete(&1, "/auth/logout", %{"_csrf_token" => other.csrf}))
      assert_session_stays(other.token)
    end

    test "a cross-site form with no token: refused, the session stays", %{app: app} do
      assert_refused(app, fn conn ->
        conn
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> put_req_header("origin", "https://attacker.example")
        |> post("/auth/logout", "_method=delete")
      end)
    end

    test "GET /auth/logout is no route, the session stays", %{app: app} do
      assert (app.page |> browser() |> get("/auth/logout")).status == 404
      assert_session_stays(app.token)
    end
  end

  # -- criterion 3 ------------------------------------------------------------

  describe "DELETE /auth/logout with no session (criterion 3)" do
    defp provider_hits(fp),
      do: for(what <- [:discovery, :jwks, :token], do: FakeProvider.hits(fp, what))

    test "never logged in: redirects to /login with no provider call", %{fp: fp} do
      page = get(build_conn(), "/login")
      before = provider_hits(fp)

      conn = logout(%{page: page, csrf: csrf_token(page)})

      assert redirect_location(conn) == "/login"
      assert provider_hits(fp) == before
    end

    test "the session is gone on the server: redirects to /login", %{fp: fp} do
      app = open_app()
      :ok = Sessions.delete(app.token)
      before = provider_hits(fp)

      assert app |> logout() |> redirect_location() == "/login"
      assert provider_hits(fp) == before
    end

    test "the session is expired: redirects to /login", %{clock: clock} do
      app = open_app()
      set_time(clock, t0() + 8 * 60 * 60_000 + 1)

      assert app |> logout() |> redirect_location() == "/login"
    end

    @tag logout: "local"
    test "logout = local: redirects to /login" do
      page = get(build_conn(), "/login")
      conn = logout(%{page: page, csrf: csrf_token(page)})

      assert redirect_location(conn) == "/login"
    end
  end

  # -- criterion 4 ------------------------------------------------------------

  describe "RP-initiated logout (criterion 4)" do
    test "redirects to end_session_endpoint with the two parameters", %{fp: fp} do
      app = open_app()
      conn = logout(app)
      {endpoint, params} = rp_logout_request(conn)

      assert endpoint == fp.issuer <> "/protocol/openid-connect/logout"
      assert params["id_token_hint"] == @id_token
      assert params["post_logout_redirect_uri"] == @post_logout_uri

      # client_id is permitted, but it must be the client ID of the app.
      assert Map.get(params, "client_id", fp.client_id) == fp.client_id

      assert Enum.sort(Map.keys(params) -- ["client_id"]) ==
               ["id_token_hint", "post_logout_redirect_uri"]

      # The Location has the id_token: no cache and no referrer.
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
      assert_session_gone(app.token)
    end

    @tag logout: "auto"
    test "logout = auto in the config gives the same as the default", %{fp: fp} do
      {endpoint, _params} = open_app() |> logout() |> rp_logout_request()
      assert endpoint == fp.issuer <> "/protocol/openid-connect/logout"
    end

    @tag endpoint_url: [scheme: "http", host: "localhost", port: 4000]
    test "post_logout_redirect_uri has the scheme, host and port of the redirect URI" do
      {_endpoint, params} = open_app() |> logout() |> rp_logout_request()
      assert params["post_logout_redirect_uri"] == "http://localhost:4000/auth/logged-out"
    end

    @tag end_session: "https://logout.idp.test/end?tenant=a%26b"
    test "keeps the query of end_session_endpoint" do
      {endpoint, params} = open_app() |> logout() |> rp_logout_request()

      assert endpoint == "https://logout.idp.test/end"
      assert params["tenant"] == "a&b"
      assert params["id_token_hint"] == @id_token
      assert params["post_logout_redirect_uri"] == @post_logout_uri
    end

    test "request parameters do not change the redirect (no open redirect)", %{fp: fp} do
      conn =
        logout(open_app(), %{
          "id_token_hint" => "attacker-hint",
          "post_logout_redirect_uri" => "https://attacker.example/",
          "end_session_endpoint" => "https://attacker.example/",
          "return_to" => "https://attacker.example/",
          "state" => "attacker-state"
        })

      {endpoint, params} = rp_logout_request(conn)

      assert endpoint == fp.issuer <> "/protocol/openid-connect/logout"
      assert params["id_token_hint"] == @id_token
      assert params["post_logout_redirect_uri"] == @post_logout_uri
      refute redirect_location(conn) =~ "attacker"
    end

    test "after a login, id_token_hint is the ID token of the provider", %{fp: fp} do
      {:ok, role} =
        Role.new(%{
          "name" => "viewer",
          "groups" => ["/mqtt-lens/dev"],
          "allow" => ["plant/#"],
          "deny" => []
        })

      Application.put_env(:mqtt_lens, :roles, [role])

      login = get(build_conn(), "/auth/login")
      query = URI.decode_query(URI.parse(redirect_location(login)).query)
      code = FakeProvider.authorize(fp, query)

      callback =
        build_conn()
        |> put_req_cookie(@flow_cookie, login.resp_cookies[@flow_cookie].value)
        |> get("/auth/callback", %{"code" => code, "state" => query["state"]})

      assert redirect_location(callback) == "/"
      page = callback |> recycle() |> get("/")

      {_endpoint, params} =
        %{page: page, csrf: csrf_token(page)} |> logout() |> rp_logout_request()

      assert [%{"id_token" => id_token}] = FakeProvider.issued_tokens(fp)
      assert params["id_token_hint"] == id_token
    end
  end

  # -- criterion 5 ------------------------------------------------------------

  describe "local logout (criterion 5)" do
    @tag logout: "local"
    test "logout = local, also when discovery has end_session_endpoint" do
      app = open_app()

      app |> logout() |> assert_local_logout()
      assert_session_gone(app.token)
    end

    @tag end_session: nil
    test "logout = auto and discovery has no end_session_endpoint" do
      app = open_app()

      app |> logout() |> assert_local_logout()
      assert_session_gone(app.token)
    end

    @tag no_worker: true
    test "logout = auto and the provider is not ready" do
      app = open_app()

      app |> logout() |> assert_local_logout()
      assert_session_gone(app.token)
    end
  end

  # -- criterion 6 ------------------------------------------------------------

  describe "GET /auth/logged-out (criterion 6)" do
    defp logged_out_page(conn \\ build_conn()), do: get(conn, "/auth/logged-out")

    test "shows the fixed text and a link to /auth/login, with no session" do
      html = html_response(logged_out_page(), 200)
      doc = LazyHTML.from_document(html)

      text = doc |> LazyHTML.query("body") |> LazyHTML.text() |> String.split() |> Enum.join(" ")
      assert text =~ @page_text
      assert doc |> LazyHTML.query("a[href='/auth/login']") |> Enum.count() == 1
    end

    test "does not redirect" do
      conn = logged_out_page()
      doc = conn |> html_response(200) |> LazyHTML.from_document()

      assert get_resp_header(conn, "location") == []
      assert get_resp_header(conn, "refresh") == []

      refreshes =
        for value <- doc |> LazyHTML.query("meta") |> LazyHTML.attribute("http-equiv"),
            String.downcase(value) == "refresh",
            do: value

      assert refreshes == []
    end

    test "is the same for each request: no session data, query parameter or cookie" do
      plain = logged_out_page()
      app = open_app()

      full =
        app.page
        |> browser()
        |> put_req_cookie("extra", "injected-cookie")
        |> put_req_header("accept-language", "el")
        |> get("/auth/logged-out?name=injected&error=injected")

      body = html_response(plain, 200)
      assert html_response(full, 200) == body
      refute body =~ "injected"
      refute body =~ "Alice"

      # The page starts no session and does not change one.
      assert get_resp_header(plain, "set-cookie") == []
      assert get_resp_header(full, "set-cookie") == []
      assert_session_stays(app.token)
    end

    test "works when Auth.Sessions is not running" do
      page = open_app().page
      :ok = stop_supervised(Sessions)

      assert page |> browser() |> get("/auth/logged-out") |> html_response(200)
    end

    test "is not a LiveView and is GET only" do
      routes =
        Enum.filter(MqttLensWeb.Router.__routes__(), &(&1.path == "/auth/logged-out"))

      assert [%{verb: :get, metadata: metadata}] = routes
      refute Map.has_key?(metadata, :phoenix_live_view)
      refute html_response(logged_out_page(), 200) =~ "data-phx-"

      assert post(build_conn(), "/auth/logged-out").status == 404
    end

    test "has the standard response headers" do
      conn = logged_out_page()
      assert html_response(conn, 200)

      for {name, value} <- [
            {"strict-transport-security", "max-age=63072000; includeSubDomains"},
            {"x-content-type-options", "nosniff"},
            {"referrer-policy", "no-referrer"},
            {"cross-origin-opener-policy", "same-origin"},
            {"cross-origin-resource-policy", "same-origin"},
            {"permissions-policy", "camera=(), microphone=(), geolocation=()"},
            {"cache-control", "no-store"}
          ] do
        assert get_resp_header(conn, name) == [value]
      end

      # MqttLensWeb.HeadersTest checks each directive of the /login policy.
      csp = get_resp_header(conn, "content-security-policy")
      assert [_] = csp
      assert csp == get_resp_header(get(build_conn(), "/login"), "content-security-policy")
    end

    test "has no inline script and no inline style" do
      doc = logged_out_page() |> html_response(200) |> LazyHTML.from_document()

      for script <- LazyHTML.query(doc, "script") do
        assert LazyHTML.attribute(script, "src") != []
      end

      assert Enum.empty?(LazyHTML.query(doc, "style"))
      assert Enum.empty?(LazyHTML.query(doc, "[style]"))
    end
  end

  # -- criterion 8 ------------------------------------------------------------

  describe "CSP form-action (criterion 8)" do
    @tag end_session: "https://logout.idp.test:8443/realms/test/logout"
    test "the page with the logout form permits the origin of the logout redirect" do
      app = open_app()
      uri = app |> logout() |> redirect_location() |> URI.parse()
      origin = "#{uri.scheme}://#{uri.host}:#{uri.port}"

      assert origin == "https://logout.idp.test:8443"
      assert origin in form_action(app.page)
    end
  end

  defmodule LogProbe do
    @moduledoc false
    # A :logger handler that sends each event to the test process.
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
  end
end
