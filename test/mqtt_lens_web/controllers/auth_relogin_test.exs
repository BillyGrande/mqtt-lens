defmodule MqttLensWeb.AuthReloginTest do
  @moduledoc """
  `GET /auth/callback` in a browser that has a session cookie already
  (ml-y05.35.1.3).

  Specs: features/oidc-login.md ("Login flow" step 2 and the table of callback
  results), features/sessions.md ("Socket lifetime (T12)"),
  architecture/observability.md (never-logged values).

  The contract that these tests use:

    * The earlier session is the session of the token in the session cookie of
      the callback request. The cookie is `SameSite=Lax` and the callback is a
      top-level GET, so the browser sends it.
    * A provider answer that proves the identity ends the earlier session, with
      a role (redirect to "/") and with no role (403). The app deletes it before
      it makes the new session.
    * A callback that fails before that point changes nothing: not the session,
      not its sockets, not the session cookie.
    * Only the session of this browser ends. Other sessions of the same user
      stay.

  A failed userinfo step (`groups_source = "userinfo"`, 403) is the same as a
  login with no role (decision of 2026-12-24 in the task): the checked ID token
  proves the identity, and the rights are not known. So the earlier session ends
  (fail closed).

  The test browser is `Phoenix.ConnTest` with `recycle/1`: each request sends
  the cookies of the response before it.

  Not async: the tests change app env keys, replace `Auth.Sessions`, start the
  worker under its default name, set the Logger level to `:info` (the prod
  level) and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig
  alias Phoenix.Socket.Broadcast

  @moduletag :tmp_dir
  @moduletag :capture_log

  @session_cookie "__Host-mlens"
  @flow_cookie "__Host-mlens-flow"
  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @role_group "/mqtt-lens/dev"
  @earlier_id_token "eyJhbGciOiJSUzI1NiJ9.earlier-test-payload.earlier-test-signature"
  @idle_timeout_ms 30 * 60_000

  # The limit of the wait for a ready worker (less than the request timeout of
  # the app, 10 s). The wait ends at once when the worker is ready.
  @wait_ms 9_000
  @warm_up_ms 60_000

  # -- setup ------------------------------------------------------------------

  # The first discovery loads many modules, and that is slow under load
  # (ml-k5y). See `MqttLens.Auth.OidcTest`.
  setup_all do
    fp = FakeProvider.start!()
    start_supervised!({Oidc, name: __MODULE__, issuer: fp.issuer, insecure_http_issuer: true})
    wait_ready(__MODULE__, @warm_up_ms)
  end

  # Tags:
  #   oidc: map          - more [oidc] keys for MqttLens.Config.Oidc.load!/2
  #   sessions: keyword  - start options of the test Auth.Sessions
  setup ctx do
    keep_env([:oidc, :roles])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)

    fp = FakeProvider.start!()
    # The new login is a different user than the earlier session (Alice).
    log_in_as(fp, "user-2", "Bob", [@role_group])

    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    Application.put_env(:mqtt_lens, :roles, [role()])
    clock = start_test_sessions(ctx[:sessions] || [])

    start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
    :ok = wait_ready(Oidc, @wait_ms)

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

    OidcConfig.load!(%{"oidc" => Map.merge(table, ctx[:oidc] || %{})}, @endpoint_url)
  end

  defp role do
    {:ok, role} =
      Role.new(%{
        "name" => "viewer",
        "groups" => [@role_group],
        "allow" => ["plant/#"],
        "deny" => []
      })

    role
  end

  defp wait_ready(name, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_ready(name, deadline)
  end

  defp do_wait_ready(name, deadline) do
    cond do
      Oidc.ready?(name) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the provider worker did not become ready")

      true ->
        Process.sleep(10)
        do_wait_ready(name, deadline)
    end
  end

  # -- provider helpers -------------------------------------------------------

  defp log_in_as(fp, sub, name, groups) do
    FakeProvider.put_id_token_claims(
      fp,
      &Map.merge(&1, %{"sub" => sub, "name" => name, "groups" => groups})
    )
  end

  defp no_role(fp), do: log_in_as(fp, "user-1", "Alice", ["/not-a-role-group"])

  # -- browser helpers --------------------------------------------------------

  # A browser with a valid session of Alice on "/".
  defp open_app(extra \\ %{}) do
    token = create_session!(Map.merge(%{id_token: @earlier_id_token}, extra))
    page = token |> logged_in_conn() |> get("/")
    assert html_response(page, 200) =~ "Alice"
    %{token: token, page: page}
  end

  # GET /auth/login in the browser of `conn`.
  defp start_login(conn) do
    conn = conn |> recycle() |> get("/auth/login")
    query = URI.decode_query(URI.parse(location(conn)).query)
    %{conn: conn, query: query}
  end

  # The provider sends the browser back to GET /auth/callback.
  defp callback(login, params), do: login.conn |> recycle() |> get("/auth/callback", params)

  defp good_params(login, fp) do
    %{"code" => FakeProvider.authorize(fp, login.query), "state" => login.query["state"]}
  end

  defp log_in_again(conn, fp) do
    login = start_login(conn)
    callback(login, good_params(login, fp))
  end

  # The next page of the same browser.
  defp open_root(conn), do: conn |> recycle() |> get("/")

  defp location(conn) do
    assert conn.status in [302, 303], "expected a redirect, got #{conn.status}"
    assert [location] = get_resp_header(conn, "location")
    location
  end

  defp session_cookie_headers(conn) do
    conn
    |> get_resp_header("set-cookie")
    |> Enum.filter(&String.starts_with?(&1, @session_cookie <> "="))
  end

  defp assert_drops_session_cookie(conn) do
    assert [header] = session_cookie_headers(conn)

    [pair | attrs] = String.split(header, ~r/;\s*/)
    attrs = Enum.map(attrs, &String.downcase/1)

    assert pair == @session_cookie <> "=", "the response does not drop the session cookie"
    assert "max-age=0" in attrs
    # A browser ignores a __Host- cookie without these.
    assert "secure" in attrs
    assert "path=/" in attrs
    refute Enum.any?(attrs, &String.starts_with?(&1, "domain"))
  end

  # -- session helpers --------------------------------------------------------

  defp new_token(conn), do: get_session(conn, token_key("probe-token-for-the-key-name"))

  # The callback made a new session, and the browser can use it.
  defp assert_logged_in(conn, name) do
    assert location(conn) == "/"
    assert token = new_token(conn)
    assert {:ok, _session} = Sessions.lookup(token)
    assert get_session(conn, :live_socket_id) == socket_id(token)

    page = open_root(conn)
    assert html_response(page, 200) =~ "Signed in as #{name}"
    {:ok, view, _html} = live(page)
    assert render(view) =~ "Signed in as #{name}"
    token
  end

  defp assert_session_gone(token),
    do: assert(match?({:error, _}, Sessions.lookup(token)), "the earlier session is still valid")

  defp assert_session_stays(token), do: assert({:ok, _} = Sessions.lookup(token))

  defp session_count, do: Sessions |> :sys.get_state() |> Map.fetch!(:sessions) |> table_size()
  defp table_size(table), do: :ets.info(table, :size)

  # From now on, no session can be made. The sessions that exist stay.
  defp close_session_table do
    :sys.replace_state(Sessions, &%{&1 | max_sessions: 0})
    :ok
  end

  defp watch_disconnect(token),
    do: :ok = Phoenix.PubSub.subscribe(MqttLens.PubSub, socket_id(token))

  defp assert_one_disconnect(token) do
    topic = socket_id(token)
    assert_receive %Broadcast{topic: ^topic, event: "disconnect"}, 1_000
    refute_receive %Broadcast{topic: ^topic}, 100
  end

  defp refute_disconnect(token) do
    topic = socket_id(token)
    refute_receive %Broadcast{topic: ^topic}, 100
  end

  # Opens two tabs of the browser of `app`, and one tab of a second browser of
  # the same user. `fun` must stop only the tabs of `app`.
  defp assert_stops_only_own_views(app, fun) do
    other = open_app()
    {:ok, tab_1, _html} = live(app.page)
    {:ok, tab_2, _html} = app.page |> recycle() |> live("/")
    {:ok, other_tab, _html} = live(other.page)

    ref_1 = Process.monitor(tab_1.pid)
    ref_2 = Process.monitor(tab_2.pid)
    other_ref = Process.monitor(other_tab.pid)

    fun.()

    assert_receive {:DOWN, ^ref_1, :process, _pid, _reason}, 1_000
    assert_receive {:DOWN, ^ref_2, :process, _pid, _reason}, 1_000
    refute_receive {:DOWN, ^other_ref, :process, _pid, _reason}, 200
    assert_session_stays(other.token)
  end

  # -- criterion 1 ------------------------------------------------------------

  describe "a login with a role (criterion 1)" do
    test "deletes the earlier session, and the new session works", %{fp: fp} do
      app = open_app()
      conn = log_in_again(app.page, fp)

      token = assert_logged_in(conn, "Bob")
      assert token != app.token
      assert_session_gone(app.token)
      assert session_count() == 1
    end

    test "the earlier cookie goes to /login", %{fp: fp} do
      app = open_app()
      assert location(log_in_again(app.page, fp)) == "/"

      assert app.page |> open_root() |> location() == "/login"
    end

    test "sends one disconnect broadcast for the earlier session", %{fp: fp} do
      app = open_app()
      watch_disconnect(app.token)

      assert location(log_in_again(app.page, fp)) == "/"
      assert_one_disconnect(app.token)
    end

    test "stops the open tabs of the earlier session and no other tab", %{fp: fp} do
      app = open_app()

      assert_stops_only_own_views(app, fn ->
        assert location(log_in_again(app.page, fp)) == "/"
      end)
    end

    test "is the same when the same user logs in again", %{fp: fp} do
      log_in_as(fp, "user-1", "Alice", [@role_group])
      app = open_app()
      watch_disconnect(app.token)

      token = app.page |> log_in_again(fp) |> assert_logged_in("Alice")

      assert token != app.token
      assert_session_gone(app.token)
      assert_one_disconnect(app.token)
    end
  end

  # -- criterion 2 ------------------------------------------------------------

  describe "a login with no role (criterion 2)" do
    setup %{fp: fp}, do: no_role(fp)

    test "deletes the earlier session and makes no new one", %{fp: fp} do
      app = open_app()
      conn = log_in_again(app.page, fp)

      assert html_response(conn, 403)
      assert_session_gone(app.token)
      assert session_count() == 0
    end

    test "drops the session cookie", %{fp: fp} do
      app = open_app()
      conn = log_in_again(app.page, fp)

      assert conn.status == 403
      assert_drops_session_cookie(conn)
    end

    test "GET / goes to /login, also with the earlier cookie", %{fp: fp} do
      app = open_app()
      conn = log_in_again(app.page, fp)

      assert conn.status == 403
      assert conn |> open_root() |> location() == "/login"
      assert app.page |> open_root() |> location() == "/login"
    end

    test "sends one disconnect broadcast for the earlier session", %{fp: fp} do
      app = open_app()
      watch_disconnect(app.token)

      assert log_in_again(app.page, fp).status == 403
      assert_one_disconnect(app.token)
    end

    test "stops the open tabs of the earlier session and no other tab", %{fp: fp} do
      app = open_app()

      assert_stops_only_own_views(app, fn ->
        assert log_in_again(app.page, fp).status == 403
      end)
    end

    @tag oidc: %{"groups_source" => "userinfo"}
    test "is the same when the groups come from userinfo", %{fp: fp} do
      FakeProvider.put_userinfo(fp, claims: &Map.put(&1, "groups", ["/not-a-role-group"]))
      app = open_app()
      conn = log_in_again(app.page, fp)

      assert html_response(conn, 403)
      assert length(FakeProvider.userinfo_requests(fp)) == 1
      assert_session_gone(app.token)
      assert_drops_session_cookie(conn)
    end
  end

  # -- criterion 2, a failed userinfo step -------------------------------------

  # The userinfo answers have a group with a role. So the 403 page can come only
  # from the failed step.
  defp userinfo_failure(:error_status), do: [status: 500]
  defp userinfo_failure(:wrong_sub), do: [claims: &Map.put(&1, "sub", "user-9")]
  defp userinfo_failure(:wrong_content_type), do: [content_type: "application/jwt", body: :jwt]
  defp userinfo_failure(:no_answer), do: [close: true]

  describe "a login with a failed userinfo step (criterion 2)" do
    @describetag oidc: %{"groups_source" => "userinfo"}

    # The sub of the ID token is the sub of the default userinfo answer.
    setup %{fp: fp}, do: log_in_as(fp, "user-1", "Alice", [@role_group])

    test "a good userinfo answer gives a login (the check of this setup)", %{fp: fp} do
      FakeProvider.put_userinfo(fp, [])
      build_conn() |> log_in_again(fp) |> assert_logged_in("Alice")
    end

    for name <- [:error_status, :wrong_sub, :wrong_content_type, :no_answer] do
      test "#{name}: 403, the earlier session and the cookie are gone", %{fp: fp} do
        FakeProvider.put_userinfo(fp, userinfo_failure(unquote(name)))
        app = open_app()
        watch_disconnect(app.token)

        conn = log_in_again(app.page, fp)

        assert html_response(conn, 403)
        assert length(FakeProvider.userinfo_requests(fp)) == 1
        assert_session_gone(app.token)
        assert session_count() == 0
        assert_one_disconnect(app.token)
        assert_drops_session_cookie(conn)
        assert conn |> open_root() |> location() == "/login"
        assert app.page |> open_root() |> location() == "/login"
      end

      test "#{name}: 403 also with no earlier session", %{fp: fp} do
        FakeProvider.put_userinfo(fp, userinfo_failure(unquote(name)))
        conn = log_in_again(build_conn(), fp)

        assert html_response(conn, 403)
        assert session_count() == 0
        assert conn |> open_root() |> location() == "/login"
      end
    end

    test "stops the open tabs of the earlier session and no other tab", %{fp: fp} do
      FakeProvider.put_userinfo(fp, userinfo_failure(:error_status))
      app = open_app()

      assert_stops_only_own_views(app, fn ->
        assert log_in_again(app.page, fp).status == 403
      end)
    end
  end

  # -- criterion 3 ------------------------------------------------------------

  describe "the earlier session is deleted before the new one is made (criterion 3)" do
    @tag sessions: [max_sessions: 1]
    test "a login works when only the earlier session fills the table", %{fp: fp} do
      app = open_app()

      app.page |> log_in_again(fp) |> assert_logged_in("Bob")
      assert_session_gone(app.token)
    end

    @tag sessions: [max_per_sub: 2]
    test "a login of a user at the session limit ends no session of another browser", %{
      fp: fp,
      clock: clock
    } do
      log_in_as(fp, "user-1", "Alice", [@role_group])
      # The oldest session of the user is in another browser.
      other = open_app()
      set_time(clock, t0() + 1_000)
      app = open_app()
      set_time(clock, t0() + 2_000)

      app.page |> log_in_again(fp) |> assert_logged_in("Alice")

      assert_session_gone(app.token)
      assert_session_stays(other.token)
    end

    test "no new session possible: 503, the earlier session and the cookie are gone", %{fp: fp} do
      app = open_app()
      watch_disconnect(app.token)
      close_session_table()

      conn = log_in_again(app.page, fp)

      assert conn.status == 503
      assert_drops_session_cookie(conn)
      assert_session_gone(app.token)
      assert_one_disconnect(app.token)
      assert app.page |> open_root() |> location() == "/login"
    end

    @tag sessions: [max_sessions: 1]
    test "no new session possible: 503 drops also a cookie with an unknown token", %{fp: fp} do
      app = open_app()
      :ok = Sessions.delete(app.token)
      other = open_app()

      conn = log_in_again(app.page, fp)

      assert conn.status == 503
      assert_drops_session_cookie(conn)
      assert_session_stays(other.token)
    end
  end

  # -- criterion 4 ------------------------------------------------------------

  # {name, status} of each failure before the identity is proved.
  @failures [
    no_flow_cookie: 400,
    unknown_flow: 400,
    used_flow: 400,
    wrong_state: 400,
    no_state: 400,
    no_code: 400,
    provider_error: 400,
    code_refused: 400,
    id_token_signature: 400,
    id_token_nonce: 400,
    id_token_expired: 400,
    provider_not_ready: 503
  ]

  # A link of a strange site to the callback: the browser started no login.
  defp fail(:no_flow_cookie, page, _fp) do
    page |> recycle() |> get("/auth/callback", %{"code" => "strange", "state" => "strange"})
  end

  defp fail(:unknown_flow, page, _fp) do
    page
    |> recycle()
    |> put_req_cookie(@flow_cookie, Base.url_encode64(:crypto.strong_rand_bytes(32)))
    |> get("/auth/callback", %{"code" => "strange", "state" => "strange"})
  end

  defp fail(:used_flow, page, fp) do
    login = start_login(page)
    params = good_params(login, fp)
    assert callback(login, %{params | "state" => "strange"}).status == 400
    callback(login, params)
  end

  defp fail(:wrong_state, page, fp) do
    login = start_login(page)
    callback(login, %{good_params(login, fp) | "state" => "strange"})
  end

  defp fail(:no_state, page, fp) do
    login = start_login(page)
    callback(login, Map.delete(good_params(login, fp), "state"))
  end

  defp fail(:no_code, page, fp) do
    login = start_login(page)
    callback(login, Map.delete(good_params(login, fp), "code"))
  end

  defp fail(:provider_error, page, _fp) do
    login = start_login(page)
    callback(login, %{"error" => "access_denied", "state" => login.query["state"]})
  end

  defp fail(:code_refused, page, _fp) do
    login = start_login(page)
    callback(login, %{"code" => "not-a-code", "state" => login.query["state"]})
  end

  defp fail(:id_token_signature, page, fp) do
    FakeProvider.put_signing(fp, :wrong_key)
    log_in_again(page, fp)
  end

  defp fail(:id_token_nonce, page, fp) do
    FakeProvider.put_id_token_claims(fp, &Map.put(&1, "nonce", "not-the-flow-nonce"))
    log_in_again(page, fp)
  end

  defp fail(:id_token_expired, page, fp) do
    exp = System.system_time(:second) - 120
    FakeProvider.put_id_token_claims(fp, &Map.put(&1, "exp", exp))
    log_in_again(page, fp)
  end

  defp fail(:provider_not_ready, page, fp) do
    login = start_login(page)
    params = good_params(login, fp)
    :ok = stop_supervised(Oidc)
    callback(login, params)
  end

  describe "a callback that proves no identity changes nothing (criterion 4)" do
    for {name, status} <- @failures do
      test "#{name}: #{status}, the earlier session stays", %{fp: fp} do
        app = open_app()
        {:ok, view, _html} = live(app.page)
        watch_disconnect(app.token)

        conn = fail(unquote(name), app.page, fp)

        assert conn.status == unquote(status)
        assert session_cookie_headers(conn) == [], "the response changes the session cookie"
        assert_session_stays(app.token)
        assert session_count() == 1
        refute_disconnect(app.token)
        assert render(view) =~ "Signed in as Alice"
        assert conn |> open_root() |> html_response(200) =~ "Signed in as Alice"
      end
    end
  end

  # -- criterion 5 ------------------------------------------------------------

  # A browser with no valid session.
  defp browser(:no_cookie, _clock), do: build_conn()

  # The cookie has the CSRF state of the login page and no session token.
  defp browser(:cookie_with_no_token, _clock) do
    page = get(build_conn(), "/login")
    assert [_] = session_cookie_headers(page)
    page
  end

  defp browser(:unreadable_cookie, _clock),
    do: put_req_cookie(build_conn(), @session_cookie, "not-a-session-cookie")

  defp browser(:unknown_token, _clock) do
    app = open_app()
    :ok = Sessions.delete(app.token)
    app.page
  end

  defp browser(:expired_session, clock) do
    app = open_app()
    set_time(clock, t0() + @idle_timeout_ms + 1)
    app.page
  end

  describe "a login with no valid earlier session (criterion 5)" do
    for name <- [
          :no_cookie,
          :cookie_with_no_token,
          :unreadable_cookie,
          :unknown_token,
          :expired_session
        ] do
      test "#{name}: a login with a role works", %{fp: fp, clock: clock} do
        conn = unquote(name) |> browser(clock) |> log_in_again(fp)
        assert_logged_in(conn, "Bob")
      end

      test "#{name}: a login with no role gives the 403 page", %{fp: fp, clock: clock} do
        no_role(fp)
        conn = unquote(name) |> browser(clock) |> log_in_again(fp)

        assert html_response(conn, 403)
        assert conn |> open_root() |> location() == "/login"
      end
    end
  end

  # -- criterion 6 ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_auth_relogin_test_log_probe
    _ = :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  defp probe_dump(acc \\ "") do
    receive do
      {:log_probe, event} -> probe_dump(acc <> event_dump(event))
    after
      100 -> acc
    end
  end

  defp event_dump(event),
    do: event_text(event) <> inspect(event, limit: :infinity, printable_limit: :infinity) <> "\n"

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp event_text(_event), do: ""

  defp cookie_value(conn, name) do
    case conn.resp_cookies[name] do
      %{value: value} -> value
      _ -> nil
    end
  end

  # Logs in again in the browser of a valid session. Checks the captured log
  # text and the log events at the Logger level :info (the prod level).
  defp check_logs(app, fp) do
    attach_log_probe()
    ref = make_ref()

    captured =
      capture_log([level: :debug], fn ->
        login = start_login(app.page)
        send(self(), {ref, login, callback(login, good_params(login, fp))})
      end)

    assert_received {^ref, login, conn}
    assert [tokens] = FakeProvider.issued_tokens(fp)
    "sessions:" <> earlier_hash = socket_id(app.token)

    secrets = [
      {"earlier session token", app.token},
      {"earlier session token hash", earlier_hash},
      {"earlier id_token", @earlier_id_token},
      {"earlier session cookie", cookie_value(app.page, @session_cookie)},
      {"new session token", conn.status in [302, 303] && new_token(conn)},
      {"new session cookie", cookie_value(conn, @session_cookie)},
      {"flow cookie", cookie_value(login.conn, @flow_cookie)},
      {"id_token", tokens["id_token"]},
      {"access_token", tokens["access_token"]},
      {"refresh_token", tokens["refresh_token"]}
    ]

    # The log has the login event, so the check reads a real log.
    dump = captured <> probe_dump()
    assert dump =~ ~r/login_(success|denied|failed)/

    for {name, secret} <- secrets, is_binary(secret) and secret != "" do
      refute String.contains?(dump, secret), "the log has the #{name}"
    end

    assert_session_gone(app.token)
    conn
  end

  describe "no secret value in a log line (criterion 6)" do
    test "a login with a role", %{fp: fp} do
      assert open_app() |> check_logs(fp) |> location() == "/"
    end

    test "a login with no role", %{fp: fp} do
      no_role(fp)
      assert check_logs(open_app(), fp).status == 403
    end

    @tag oidc: %{"groups_source" => "userinfo"}
    test "a login with a failed userinfo step", %{fp: fp} do
      FakeProvider.put_userinfo(fp, userinfo_failure(:error_status))
      assert check_logs(open_app(), fp).status == 403
    end

    test "a login when no new session is possible", %{fp: fp} do
      app = open_app()
      close_session_table()
      assert check_logs(app, fp).status == 503
    end
  end

  defmodule LogProbe do
    @moduledoc false
    # A :logger handler that sends each event to the test process.
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
  end
end
