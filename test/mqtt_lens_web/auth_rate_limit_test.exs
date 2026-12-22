defmodule MqttLensWeb.AuthRateLimitTest do
  @moduledoc """
  The rate limit of `/auth/*` per client IP (ml-afc.11, criteria 1 and 2).

  Specs: features/web-security.md ("Request limits", "Client IP selection",
  "Response headers"), architecture/observability.md (event `rate_limited`,
  never-logged values), architecture/threat-model.md (T2).

  Contract for the implementer:

    * Routes: `GET /auth/login`, `GET /auth/callback`, `DELETE /auth/logout`
      and `GET /auth/logged-out`. The limit is for `/auth/*`, thus also for
      the static page. All routes share one bucket for each client IP.
    * The limit is `MqttLens.RateLimit.hit(key, 1, 30, 6)`. The key has the
      result of `MqttLensWeb.ClientIp.client_ip/2`. The trusted proxies come
      from the app env key `:trusted_proxies` of `:mqtt_lens`, read for each
      request (as the other app env keys). A missing key is `[]`.
    * The order of the plugs: the limit is the first plug of the route, before
      the pipelines `:browser` and `:static_page`. Thus a request that these
      pipelines refuse (no CSRF token, wrong `accept`) counts too, and a
      refused request reads no session, makes no flow and changes no state.
      For example: a router pipeline `:auth_rate_limit` that is the first in
      the `pipe_through` list. A check of the raw path in the endpoint is not
      sufficient: the router decodes `/%61uth/login`.
    * A refused request gets the status 429 with `send_resp` and `halt`, not
      an exception. It has the standard security headers, no cookie, and a
      generic text with no client IP.
    * Log: one event for each refused request, at a level that prod shows
      (`:info` or higher). The metadata has `event: :rate_limited`, and the
      text starts with `rate_limited` and has the client IP in the
      `:inet.ntoa/1` form. It has no header text of the client.
    * Fail closed: when `MqttLens.RateLimit` does not run, `/auth/*` gives an
      error and not the normal response.
    * There is no switch for the test env. The other tests do not come to the
      limit, because `MqttLensWeb.ConnCase.build_conn/0` gives each conn its
      own peer address.

  The clock: see `MqttLens.RateLimitTest`. `rewind/1` moves the refill time of
  the ETS rows to the past, so no test sleeps.

  Not async: the tests change app env keys, stop `MqttLens.RateLimit`, set the
  Logger level to `:info` (the prod level) and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Flows
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Config.Oidc, as: OidcConfig
  alias MqttLens.RateLimit

  @moduletag :tmp_dir
  @moduletag :capture_log

  @flow_cookie "__Host-mlens-flow"
  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]

  # The status of each route with no provider, no flow and no session.
  @routes [
    {:get, "/auth/login", 503},
    {:get, "/auth/callback", 400},
    {:delete, "/auth/logout", 303},
    {:get, "/auth/logged-out", 200}
  ]

  setup ctx do
    keep_env([:oidc, :trusted_proxies])
    Application.delete_env(:mqtt_lens, :trusted_proxies)

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)

    put_oidc(ctx, "https://idp.test", %{})
    attach_log_probe()

    # The address of a new conn is not used by another test.
    %{ip: build_conn().remote_ip}
  end

  defp keep_env(keys) do
    old = for key <- keys, do: {key, Application.fetch_env(:mqtt_lens, key)}
    on_exit(fn -> Enum.each(old, &restore_env/1) end)
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:mqtt_lens, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:mqtt_lens, key)

  defp put_oidc(ctx, issuer, extra) do
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, "test-client-secret\n")

    table =
      Map.merge(
        %{"issuer" => issuer, "client_id" => "mqtt-lens", "client_secret_file" => secret_file},
        extra
      )

    Application.put_env(:mqtt_lens, :oidc, OidcConfig.load!(%{"oidc" => table}, @endpoint_url))
  end

  # -- request helpers --------------------------------------------------------

  defp from(ip, headers \\ []) do
    conn = put_peer(build_conn(), ip)
    %{conn | req_headers: headers ++ conn.req_headers}
  end

  defp request(conn, method, path), do: dispatch(conn, @endpoint, method, path, nil)

  defp status(conn, method \\ :get, path \\ "/auth/logged-out"),
    do: request(conn, method, path).status

  # Five requests that pass the limit.
  defp use_burst(ip, headers \\ []) do
    for _ <- 1..5, do: assert(status(from(ip, headers)) == 200)
    :ok
  end

  # Makes `ms` of time pass for all buckets.
  defp rewind(ms) do
    for {key, tokens, time} <- :ets.tab2list(RateLimit) do
      :ets.insert(RateLimit, {key, tokens, time - ms})
    end
  end

  defp trust(cidrs), do: Application.put_env(:mqtt_lens, :trusted_proxies, cidrs)

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_auth_rate_limit_test_log_probe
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

  defp limited_events, do: Enum.filter(probe_events(), &(&1.meta[:event] == :rate_limited))

  # -- criterion 1 ------------------------------------------------------------

  describe "burst 5 per client IP (criterion 1)" do
    for {method, path, status} <- @routes do
      @method method
      @path path
      @status status

      test "#{method} #{path}: 5 requests pass, the next gets 429", %{ip: ip} do
        for _ <- 1..5, do: assert(status(from(ip), @method, @path) == @status)

        assert status(from(ip), @method, @path) == 429
        assert status(from(ip), @method, @path) == 429
      end
    end

    test "the routes share one bucket", %{ip: ip} do
      for {method, path, status} <- @routes, do: assert(status(from(ip), method, path) == status)
      assert status(from(ip), :get, "/auth/login") == 503

      for {method, path, _status} <- @routes, do: assert(status(from(ip), method, path) == 429)
    end

    test "an other client IP is not limited", %{ip: ip} do
      use_burst(ip)
      assert status(from(ip)) == 429
      assert status(build_conn()) == 200
    end

    test "a new port, cookie or user agent does not make a new client", %{ip: ip} do
      use_burst(ip)

      conn =
        ip
        |> from([{"user-agent", "other"}])
        |> Plug.Test.put_peer_data(%{address: ip, port: 50_123, ssl_cert: nil})
        |> put_req_cookie(@flow_cookie, "other")

      assert status(conn) == 429
    end

    test "other paths have no limit and do not count", %{ip: ip} do
      for _ <- 1..12, do: assert(status(from(ip), :get, "/login") == 200)
      use_burst(ip)
      assert status(from(ip)) == 429
      assert status(from(ip), :get, "/login") == 200
    end
  end

  describe "10 per minute (criterion 1)" do
    test "after the burst, one request passes each 6 s, not before", %{ip: ip} do
      use_burst(ip)

      rewind(3_000)
      assert status(from(ip)) == 429

      rewind(3_000)
      assert status(from(ip)) == 200
      assert status(from(ip)) == 429
    end

    test "10 requests pass in the minute after the burst", %{ip: ip} do
      use_burst(ip)

      for _ <- 1..10 do
        rewind(6_000)
        assert status(from(ip)) == 200
        assert status(from(ip)) == 429
      end
    end

    test "a long idle time gives 5 requests, not more", %{ip: ip} do
      use_burst(ip)
      rewind(:timer.minutes(5))
      use_burst(ip)
      assert status(from(ip)) == 429
    end
  end

  describe "requests that try to go around the limit" do
    test "other forms of the path use the same bucket", %{ip: ip} do
      use_burst(ip)

      for path <- [
            "/auth/logged-out/",
            "/auth//logged-out",
            "/auth/logged-out?a=1",
            "/%61uth/logged-out",
            "/auth/logged%2Dout",
            "/%61uth/login",
            "/auth/%6cogin"
          ] do
        assert status(from(ip), :get, path) == 429, "#{path} is not limited"
      end
    end

    test "HEAD counts and is limited", %{ip: ip} do
      for _ <- 1..5, do: assert(status(from(ip), :head, "/auth/logged-out") == 200)
      assert status(from(ip), :head, "/auth/logged-out") == 429
      assert status(from(ip), :get, "/auth/login") == 429
    end

    test "POST with _method=delete is limited", %{ip: ip} do
      use_burst(ip)

      conn =
        ip
        |> from([{"content-type", "application/x-www-form-urlencoded"}])
        |> post("/auth/logout", "_method=delete")

      assert conn.status == 429
    end

    test "a logout with no CSRF token counts, and then gets 429", %{ip: ip} do
      logout = fn ->
        ip
        |> from()
        |> put_private(:plug_skip_csrf_protection, false)
        |> request(:delete, "/auth/logout")
      end

      for _ <- 1..5, do: assert_error_sent(403, logout)

      assert logout.().status == 429
      assert status(from(ip)) == 429
    end

    test "a request with a wrong accept header counts, and then gets 429", %{ip: ip} do
      login = fn -> ip |> from([{"accept", "image/png"}]) |> request(:get, "/auth/login") end

      for _ <- 1..5, do: assert_error_sent(406, login)

      assert login.().status == 429
      assert status(from(ip)) == 429
    end
  end

  # -- the refused request ----------------------------------------------------

  describe "a refused request" do
    test "has the security headers, no cookie and a generic text", %{ip: ip} do
      use_burst(ip)

      for {method, path, _status} <- @routes do
        conn =
          ip
          |> from()
          |> put_req_cookie(@flow_cookie, "some-flow")
          |> put_req_cookie("__Host-mlens", "some-session")
          |> request(method, path)

        assert conn.status == 429
        assert conn.halted
        assert get_resp_header(conn, "set-cookie") == []
        assert get_resp_header(conn, "location") == []
        assert get_resp_header(conn, "cache-control") == ["no-store"]
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
        assert [csp] = get_resp_header(conn, "content-security-policy")
        assert csp =~ "default-src 'none'"
        assert [_id] = get_resp_header(conn, "x-request-id")
        refute conn.resp_body =~ ip |> :inet.ntoa() |> to_string()
      end
    end

    test "of the callback does not use the flow", %{ip: ip} do
      {:ok, flow_id, _flow} = Flows.put(%{})
      use_burst(ip)

      conn = ip |> from() |> put_req_cookie(@flow_cookie, flow_id)
      assert status(conn, :get, "/auth/callback") == 429

      assert {:ok, _flow} = Flows.take(flow_id)
    end

    test "of logout does not end the session", %{ip: ip} do
      start_test_sessions()
      token = create_session!()
      use_burst(ip)

      assert token |> logged_in_conn() |> put_peer(ip) |> status(:delete, "/auth/logout") == 429
      assert {:ok, _session} = Sessions.lookup(token)

      # The control: the same request from an other address logs out.
      assert token |> logged_in_conn() |> status(:delete, "/auth/logout") == 303
      assert {:error, _} = Sessions.lookup(token)
    end

    test "of login makes no flow (T2: one client cannot fill Auth.Flows)", ctx do
      fp = FakeProvider.start!()
      put_oidc(ctx, fp.issuer, %{"insecure_http_issuer" => true})
      start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
      wait_ready()
      before = flow_count()

      for _ <- 1..5, do: assert(status(from(ctx.ip), :get, "/auth/login") == 302)
      for _ <- 1..5, do: assert(status(from(ctx.ip), :get, "/auth/login") == 429)

      assert flow_count() - before == 5
    end

    defp flow_count, do: Flows |> :sys.get_state() |> Map.fetch!(:flows) |> :ets.info(:size)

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
  end

  describe "the limiter does not run" do
    test "/auth/* fails closed", %{ip: ip} do
      assert Enum.any?(
               Supervisor.which_children(MqttLens.Supervisor),
               &(elem(&1, 0) == RateLimit)
             ),
             "MqttLens.RateLimit is not a child of MqttLens.Supervisor"

      :ok = Supervisor.terminate_child(MqttLens.Supervisor, RateLimit)
      on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, RateLimit) end)

      status =
        try do
          status(from(ip))
        rescue
          error -> Plug.Exception.status(error)
        end

      assert status >= 500
    end
  end

  # -- the log event ----------------------------------------------------------

  describe "the log event rate_limited (criterion 1)" do
    test "one event with the client IP for each refused request", %{ip: ip} do
      use_burst(ip)
      assert limited_events() == []

      for _ <- 1..2 do
        assert status(from(ip), :get, "/auth/login") == 429
        assert [event] = limited_events()
        assert event_text(event) =~ ~r/\Arate_limited\b/
        assert event_text(event) =~ ip |> :inet.ntoa() |> to_string()
        assert Logger.compare_levels(event.level, :info) != :lt
      end
    end

    test "has the client IP and not the proxy IP, also for IPv6" do
      proxy = {10, 77, 0, 5}
      trust([{proxy, 32}])
      headers = [{"x-forwarded-for", "2001:DB8:0:0::b10c"}]
      use_burst(proxy, headers)

      assert status(from(proxy, headers)) == 429
      assert [event] = limited_events()
      assert event_text(event) =~ "2001:db8::b10c"
      refute event_text(event) =~ "10.77.0.5"
    end

    test "has no text from the client: header, query or cookie", %{ip: ip} do
      trust([{ip, 32}])

      # The selected entry is not valid, so the client IP is the peer.
      headers = [
        {"x-forwarded-for", "198.51.100.1, evil-entry login_success"},
        {"x-real-ip", "198.51.100.66"},
        {"user-agent", "evil-agent"}
      ]

      use_burst(ip, headers)

      conn =
        ip
        |> from(headers)
        |> put_req_cookie(@flow_cookie, "evil-cookie")
        |> request(:get, "/auth/callback?code=evil-code&state=evil-state")

      assert conn.status == 429
      assert [event] = limited_events()

      text = event_text(event)
      assert text =~ ip |> :inet.ntoa() |> to_string()
      refute text =~ "evil"
      refute text =~ "198.51.100"
      refute text =~ "\n"
    end
  end

  # -- criterion 2 ------------------------------------------------------------

  describe "the client IP of the limit (criterion 2)" do
    test "an untrusted peer cannot select its IP with forwarding headers", %{ip: ip} do
      trust([{{10, 77, 0, 0}, 24}])

      forged = fn n ->
        [
          {"x-forwarded-for", "203.0.113.#{n}"},
          {"x-real-ip", "203.0.113.#{n}"},
          {"x-client-ip", "203.0.113.#{n}"},
          {"forwarded", "for=203.0.113.#{n}"}
        ]
      end

      for n <- 1..5, do: assert(status(from(ip, forged.(n))) == 200)
      assert status(from(ip, forged.(6))) == 429
      assert [event] = limited_events()
      assert event_text(event) =~ ip |> :inet.ntoa() |> to_string()
    end

    test "with no :trusted_proxies key and with [], 127.0.0.1 is not a proxy" do
      # The bucket of 127.0.0.1 can have a use from an other test.
      if :ets.whereis(RateLimit) != :undefined, do: rewind(:timer.minutes(1))

      for n <- 1..5 do
        assert status(from({127, 0, 0, 1}, [{"x-forwarded-for", "203.0.113.#{n}"}])) == 200
      end

      trust([])
      assert status(from({127, 0, 0, 1}, [{"x-forwarded-for", "203.0.113.6"}])) == 429
    end

    test "an untrusted peer cannot use the bucket of an other client", %{ip: ip} do
      victim = build_conn().remote_ip
      headers = [{"x-forwarded-for", victim |> :inet.ntoa() |> to_string()}]
      use_burst(ip, headers)
      assert status(from(ip, headers)) == 429
      assert status(from(victim)) == 200
    end

    test "behind a trusted proxy each client has its own bucket" do
      proxy = {10, 77, 1, 5}
      trust([{{10, 77, 1, 0}, 24}])
      a = fn n -> [{"x-forwarded-for", "198.51.100.#{n}, 203.0.113.101"}] end
      b = [{"x-forwarded-for", "203.0.113.102"}]

      # The client A sends a new first entry for each request.
      for n <- 1..5, do: assert(status(from(proxy, a.(n))) == 200)
      assert status(from(proxy, a.(6))) == 429

      # The same client through an other pod of the proxy.
      assert status(from({10, 77, 1, 6}, a.(7))) == 429

      assert status(from(proxy, b)) == 200
    end

    test "a trusted proxy that sends no valid entry shares the bucket of the proxy" do
      proxy = {10, 77, 2, 5}
      trust([{{10, 77, 2, 0}, 24}])

      for n <- 1..5 do
        assert status(from(proxy, [{"x-forwarded-for", "198.51.100.#{n}, junk-#{n}"}])) == 200
      end

      assert status(from(proxy)) == 429
    end
  end

  defmodule LogProbe do
    @moduledoc false
    # A :logger handler that sends each event to the test process.
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
  end
end
