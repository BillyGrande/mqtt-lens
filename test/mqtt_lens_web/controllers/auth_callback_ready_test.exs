defmodule MqttLensWeb.AuthCallbackReadyTest do
  @moduledoc """
  `GET /auth/callback` when the provider is not ready (ml-s9y, criteria 1, 2
  and 5).

  Specs: features/oidc-login.md ("Discovery at startup", "Login flow" step 2 and
  the table of callback results), architecture/observability.md (never-logged
  values).

  The contract that these tests use:

    * With a flow cookie and a provider that is not ready, the answer is 503.
      This check comes before the look at the flow, the `state` and the code.
      Thus each such request gets the same answer.
    * This 503 has no `set-cookie` for the flow cookie, does not use up the flow,
      sends no token request and writes no login event. The same callback works
      when the provider is ready, in the life time of the flow. The 503 does not
      make the life time longer.
    * With no flow cookie the answer is 400, as with a provider that is ready.
    * With a provider that is ready, each answer deletes the flow cookie, and a
      flow works one time only.

  Not async: the tests change app env keys, replace `Auth.Sessions` and
  `Auth.Flows`, start the worker under its default name, set the Logger level to
  `:info` (the prod level) and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Flows
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir
  @moduletag :capture_log

  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @flow_cookie "__Host-mlens-flow"
  @flow_ttl_ms 300_000

  # The limit of each wait. A wait ends at once when its condition is true.
  @wait_ms 9_000
  @warm_up_ms 60_000

  # Why the provider is not ready.
  @not_ready [:no_worker, :no_discovery, :no_jwks]

  # -- setup ------------------------------------------------------------------

  # The first discovery loads many modules, and that is slow under load
  # (ml-k5y). See `MqttLens.Auth.OidcTest`.
  setup_all do
    fp = FakeProvider.start!()
    start_supervised!({Oidc, name: __MODULE__, issuer: fp.issuer, insecure_http_issuer: true})
    wait_until(fn -> Oidc.ready?(__MODULE__) end, @warm_up_ms)
  end

  setup ctx do
    keep_env([:oidc, :roles])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)
    attach_log_probe()

    fp = FakeProvider.start!()
    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    Application.put_env(:mqtt_lens, :roles, roles())
    start_test_sessions()

    # The life time of a flow uses this clock.
    flow_clock = :atomics.new(1, signed: true)
    start_test_flows(clock: fn -> :atomics.get(flow_clock, 1) end)

    ctx = %{fp: fp, flow_clock: flow_clock}
    make_ready(ctx)
    ctx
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
      "client_secret_file" => secret_file,
      "scopes" => ["openid", "groups"]
    }

    OidcConfig.load!(%{"oidc" => table}, @endpoint_url)
  end

  defp roles do
    {:ok, viewer} =
      Role.new(%{
        "name" => "viewer",
        "groups" => ["/mqtt-lens/dev"],
        "allow" => ["plant/#"],
        "deny" => []
      })

    [viewer]
  end

  # Replaces the application child Auth.Flows (as start_test_sessions/1 does for
  # Auth.Sessions). The application child comes back at the end.
  defp start_test_flows(opts) do
    case Supervisor.terminate_child(MqttLens.Supervisor, Flows) do
      :ok -> on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, Flows) end)
      {:error, :not_found} -> :ok
    end

    start_supervised!({Flows, opts})
  end

  defp wait_until(fun, timeout \\ @wait_ms),
    do: do_wait_until(fun, System.monotonic_time(:millisecond) + timeout)

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met in time")

      true ->
        Process.sleep(10)
        do_wait_until(fun, deadline)
    end
  end

  # -- provider state ---------------------------------------------------------

  defp start_worker(fp) do
    opts = [issuer: fp.issuer, insecure_http_issuer: true, backoff: {10, 50}]
    start_supervised!(Supervisor.child_spec({Oidc, opts}, restart: :temporary))
  end

  defp make_ready(ctx) do
    FakeProvider.set_available(ctx.fp, true)
    FakeProvider.put_jwks_answer(ctx.fp, & &1)
    if Process.whereis(Oidc) == nil, do: start_worker(ctx.fp)
    wait_until(&Oidc.ready?/0)
  end

  # As after a restart of the app during an outage of the provider.
  defp make_not_ready(_ctx, :no_worker) do
    :ok = stop_supervised(Oidc)
    refute Oidc.ready?()
  end

  defp make_not_ready(ctx, :no_discovery) do
    FakeProvider.set_available(ctx.fp, false)
    restart_worker(ctx, :discovery)
  end

  defp make_not_ready(ctx, :no_jwks) do
    FakeProvider.put_jwks_answer(ctx.fp, fn _body -> "not json" end)
    restart_worker(ctx, :jwks)
  end

  defp restart_worker(ctx, failed_request) do
    :ok = stop_supervised(Oidc)
    hits = FakeProvider.hits(ctx.fp, failed_request)
    start_worker(ctx.fp)
    # The second try shows that the worker did the first one.
    wait_until(fn -> FakeProvider.hits(ctx.fp, failed_request) >= hits + 2 end)
    refute Oidc.ready?()
  end

  # -- login helpers ----------------------------------------------------------

  # GET /auth/login and the login at the provider.
  defp start_login(fp) do
    conn = get(build_conn(), "/auth/login")
    assert [location] = get_resp_header(conn, "location")
    params = URI.decode_query(URI.parse(location).query)

    %{
      cookie: conn.resp_cookies[@flow_cookie].value,
      state: params["state"],
      nonce: params["nonce"],
      code: FakeProvider.authorize(fp, params)
    }
  end

  defp callback(login), do: callback(login.cookie, params(login))

  defp callback(cookie, params) do
    build_conn()
    |> put_req_cookie(@flow_cookie, cookie)
    |> get("/auth/callback", params)
  end

  defp params(login), do: %{"code" => login.code, "state" => login.state}

  defp flow_cookie_headers(conn) do
    for header <- get_resp_header(conn, "set-cookie"),
        String.starts_with?(header, @flow_cookie <> "="),
        do: header
  end

  defp table_size(server, key),
    do: server |> :sys.get_state() |> Map.fetch!(key) |> :ets.info(:size)

  defp session_count, do: table_size(Sessions, :sessions)
  defp flow_count, do: table_size(Flows, :flows)

  defp session_token(conn), do: get_session(conn, token_key("probe-token-for-the-key-name"))

  defp assert_logged_in(conn) do
    assert conn.status in [302, 303], "expected a login, got #{conn.status}"
    assert get_resp_header(conn, "location") == ["/"]
    assert token = session_token(conn), "no session token in the response"
    assert {:ok, %{sub: "user-1"}} = Sessions.lookup(token)
  end

  # Criterion 1: the answer for a provider that is not ready.
  defp assert_not_ready(conn, fp) do
    assert conn.status == 503
    assert conn.resp_body == "Service Unavailable"
    assert get_resp_header(conn, "location") == []
    assert flow_cookie_headers(conn) == [], "the 503 changes the flow cookie"
    assert session_token(conn) == nil, "the response has a session token"
    assert session_count() == 0, "a session was made in Auth.Sessions"
    assert FakeProvider.hits(fp, :token) == 0, "a token request went out"
  end

  # The browser deletes a `__Host-` cookie only when the header has Secure, Path=/
  # and no Domain.
  defp assert_deletes_flow_cookie(conn) do
    assert [header] = flow_cookie_headers(conn)
    [value | attrs] = header |> String.split(";") |> Enum.map(&String.trim/1)
    attrs = Enum.map(attrs, &String.downcase/1)

    assert value == @flow_cookie <> "="
    assert "max-age=0" in attrs
    assert "path=/" in attrs
    assert "secure" in attrs
    refute Enum.any?(attrs, &String.starts_with?(&1, "domain"))
  end

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_auth_callback_ready_test_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  defp probe_events(acc \\ []) do
    receive do
      {:log_probe, event} -> probe_events([event | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp event_text(%{msg: {:report, report}}), do: dump(report)
  defp event_text(%{msg: {format, args}}), do: dump({format, args})

  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  defp login_events(events) do
    for event <- events,
        name <- ["login_success", "login_failed", "login_denied"],
        to_string(event.meta[:event]) == name or event_text(event) =~ name,
        do: name
  end

  # Criterion 5. Each log event of the node counts, and the text of each answer.
  defp assert_no_secret(events, conns, login, fp) do
    secrets =
      [
        {"flow cookie", login.cookie},
        {"state", login.state},
        {"nonce", login.nonce},
        {"code", login.code},
        {"client secret", fp.client_secret}
      ] ++
        for(tokens <- FakeProvider.issued_tokens(fp), {name, value} <- tokens, do: {name, value})

    texts =
      Enum.map(events, &{"a log event", event_text(&1) <> dump(&1.msg) <> dump(&1.meta)}) ++
        Enum.map(conns, &{"an answer", &1.resp_body})

    for {place, text} <- texts, {name, value} <- secrets do
      refute String.contains?(text, value), "the #{name} is in #{place}"
    end
  end

  # -- criterion 1 ------------------------------------------------------------

  describe "a flow cookie and a provider that is not ready (criterion 1)" do
    for reason <- @not_ready do
      test "#{reason}: 503, and the same callback works when the provider is ready", ctx do
        login = start_login(ctx.fp)
        make_not_ready(ctx, unquote(reason))
        _ = probe_events()

        # A reload of the page is possible, more than one time.
        refused = [callback(login), callback(login)]
        events = probe_events()

        Enum.each(refused, &assert_not_ready(&1, ctx.fp))
        assert login_events(events) == []
        assert flow_count() == 1, "the 503 used up the flow"

        make_ready(ctx)
        logged_in = callback(login)
        assert_logged_in(logged_in)
        assert FakeProvider.hits(ctx.fp, :token) == 1
        assert_deletes_flow_cookie(logged_in)

        # The flow works one time only.
        again = callback(login)
        assert again.status == 400
        assert flow_count() == 0
        assert session_count() == 1
        assert FakeProvider.hits(ctx.fp, :token) == 1

        assert_no_secret(events ++ probe_events(), [logged_in, again | refused], login, ctx.fp)
      end
    end

    test "a request with a bad flow, state or code gets the same 503", ctx do
      login = start_login(ctx.fp)
      make_not_ready(ctx, :no_discovery)
      _ = probe_events()
      good = params(login)

      requests = [
        unknown_flow: {String.duplicate("A", 43), good},
        strange_flow: {"strange", good},
        wrong_state: {login.cookie, %{good | "state" => "strange"}},
        state_not_text: {login.cookie, %{good | "state" => %{"a" => "b"}}},
        no_state: {login.cookie, Map.delete(good, "state")},
        no_code: {login.cookie, Map.delete(good, "code")},
        no_params: {login.cookie, %{}},
        provider_error: {login.cookie, %{"error" => "access_denied", "state" => login.state}}
      ]

      statuses = for {name, {cookie, params}} <- requests, do: {name, callback(cookie, params)}

      assert Enum.map(statuses, fn {name, conn} -> {name, conn.status} end) ==
               Enum.map(requests, fn {name, _request} -> {name, 503} end)

      Enum.each(statuses, fn {_name, conn} -> assert_not_ready(conn, ctx.fp) end)
      events = probe_events()
      assert login_events(events) == []
      assert_no_secret(events, Enum.map(statuses, &elem(&1, 1)), login, ctx.fp)

      # No such request used up the flow.
      make_ready(ctx)
      assert_logged_in(callback(login))
    end

    # With no flow store, a look at the flow would end the callback process.
    test "the answer does not need the flow store", ctx do
      login = start_login(ctx.fp)
      make_not_ready(ctx, :no_worker)
      :ok = stop_supervised(Flows)

      assert_not_ready(callback(login), ctx.fp)
    end

    test "the flow works until the end of its life time", ctx do
      login = start_login(ctx.fp)
      make_not_ready(ctx, :no_worker)
      :atomics.put(ctx.flow_clock, 1, @flow_ttl_ms - 1)
      assert_not_ready(callback(login), ctx.fp)

      make_ready(ctx)
      assert_logged_in(callback(login))
    end

    test "the 503 does not make the life time of the flow longer", ctx do
      login = start_login(ctx.fp)
      make_not_ready(ctx, :no_worker)
      :atomics.put(ctx.flow_clock, 1, @flow_ttl_ms - 1)
      assert_not_ready(callback(login), ctx.fp)

      make_ready(ctx)
      :atomics.put(ctx.flow_clock, 1, @flow_ttl_ms)
      conn = callback(login)
      assert conn.status == 400
      assert_deletes_flow_cookie(conn)
      assert session_count() == 0
      assert FakeProvider.hits(ctx.fp, :token) == 0
    end
  end

  describe "no flow cookie (criterion 1)" do
    for reason <- @not_ready do
      test "#{reason}: 400, the same answer as with a provider that is ready", ctx do
        login = start_login(ctx.fp)
        request = fn -> get(build_conn(), "/auth/callback", params(login)) end
        ready = request.()

        make_not_ready(ctx, unquote(reason))
        _ = probe_events()
        not_ready = request.()

        assert ready.status == 400
        assert not_ready.status == 400
        assert not_ready.resp_body == ready.resp_body
        assert flow_cookie_headers(not_ready) == flow_cookie_headers(ready)
        assert login_events(probe_events()) == []
        assert session_count() == 0
        assert flow_count() == 1
        assert FakeProvider.hits(ctx.fp, :token) == 0
      end
    end
  end

  # -- criterion 2 ------------------------------------------------------------

  describe "a provider that is ready: each answer deletes the flow cookie (criterion 2)" do
    test "a login", ctx do
      conn = callback(start_login(ctx.fp))
      assert_logged_in(conn)
      assert_deletes_flow_cookie(conn)
    end

    test "an unknown flow", ctx do
      login = start_login(ctx.fp)
      conn = callback(String.duplicate("A", 43), params(login))
      assert conn.status == 400
      assert_deletes_flow_cookie(conn)
    end

    test "a wrong state, which also uses up the flow", ctx do
      login = start_login(ctx.fp)
      conn = callback(login.cookie, %{params(login) | "state" => "strange"})
      assert conn.status == 400
      assert_deletes_flow_cookie(conn)
      assert flow_count() == 0
      assert callback(login).status == 400
      assert FakeProvider.hits(ctx.fp, :token) == 0
    end

    test "a code that the provider refuses", ctx do
      login = start_login(ctx.fp)
      conn = callback(login.cookie, %{params(login) | "code" => "strange"})
      assert conn.status == 400
      assert_deletes_flow_cookie(conn)
    end

    test "a user with no role", ctx do
      FakeProvider.put_id_token_claims(ctx.fp, &Map.put(&1, "groups", ["/strange"]))
      conn = callback(start_login(ctx.fp))
      assert conn.status == 403
      assert_deletes_flow_cookie(conn)
    end
  end
end

defmodule MqttLensWeb.AuthCallbackReadyTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
