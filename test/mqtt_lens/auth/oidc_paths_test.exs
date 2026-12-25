defmodule MqttLens.Auth.OidcPathsTest do
  @moduledoc """
  Paths of `MqttLens.Auth.Oidc` that no other test runs (ml-s9y, criteria 3, 4
  and 5): the time of the first JWKS load, an ID token whose `kid` stays unknown
  after a refresh, and a token response with no ID token.

  Specs: features/oidc-login.md ("Discovery at startup", "Login flow" step 2 and
  the table of callback results), architecture/observability.md (never-logged
  values).

  The contract that these tests use:

    * The worker reads `:clock` for the time of the JWKS load before `ready?/1`
      gives true. The time is that of the load that gave the keys: not the start
      of the worker, not a failed load, and not the start of a slow discovery.
      The clock value before or after the JWKS request are both good.
    * After a refresh, the ID token gets all checks with the new key set.
    * A token response with no ID token gives `{:error, :token_error}`.

  A refresh that gives the key of the token is in
  `MqttLens.Auth.OidcJwksRefreshTest` and `MqttLens.Auth.OidcJwksDocumentTest`.

  Not async: the tests change app env keys, replace `Auth.Sessions`, start the
  worker under its default name, set the Logger level to `:info` (the prod
  level) and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir
  @moduletag :capture_log

  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @flow_cookie "__Host-mlens-flow"

  # The text of each value is easy to find in a log.
  @first_kid "first-kid-do-not-log-83ac"
  @token_kid "token-kid-do-not-log-4b1d"
  @other_kid "other-kid-do-not-log-19fe"
  @access_token "access-token-do-not-log-7c02"
  @refresh_token "refresh-token-do-not-log-e55b"

  @minute_ms 60_000

  # The limit of each wait. A wait ends at once when its condition is true.
  @wait_ms 9_000
  @warm_up_ms 60_000

  # -- setup ------------------------------------------------------------------

  # The first discovery loads many modules, and that is slow under load
  # (ml-k5y). See `MqttLens.Auth.OidcTest`.
  setup_all do
    fp = FakeProvider.start!()
    start_supervised!({Oidc, name: __MODULE__, issuer: fp.issuer, insecure_http_issuer: true})
    wait_until(fn -> Oidc.ready?(__MODULE__) end, @warm_up_ms)
  end

  # Tag:
  #   oidc: map - more [oidc] keys for MqttLens.Config.Oidc.load!/2
  setup ctx do
    keep_env([:oidc, :roles])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)
    attach_log_probe()

    fp = FakeProvider.start!(kids: [@first_kid])
    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    Application.put_env(:mqtt_lens, :roles, roles())
    start_test_sessions()

    %{fp: fp, clock: :atomics.new(1, signed: true)}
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

    OidcConfig.load!(%{"oidc" => Map.merge(table, ctx[:oidc] || %{})}, @endpoint_url)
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

  # :temporary - a worker that crashes does not come back, so a test sees it.
  defp start_worker(ctx, clock \\ nil) do
    opts = [
      issuer: ctx.fp.issuer,
      insecure_http_issuer: true,
      backoff: {10, 50},
      clock: clock || fn -> now(ctx) end
    ]

    start_supervised!(Supervisor.child_spec({Oidc, opts}, restart: :temporary))
  end

  # The answer to the :sys call comes after the end of the load.
  defp wait_ready(worker) do
    wait_until(&Oidc.ready?/0)
    _ = :sys.get_state(worker)
    worker
  end

  defp start_ready_worker(ctx, clock \\ nil), do: ctx |> start_worker(clock) |> wait_ready()

  defp now(ctx), do: :atomics.get(ctx.clock, 1)
  defp set_now(ctx, ms), do: :atomics.put(ctx.clock, 1, ms)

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

  defp jwks_hits(fp), do: FakeProvider.hits(fp, :jwks)

  # -- login helpers ----------------------------------------------------------

  # A full login: GET /auth/login, the login at the provider, GET /auth/callback.
  defp log_in(fp) do
    conn = get(build_conn(), "/auth/login")
    assert [location] = get_resp_header(conn, "location")
    params = URI.decode_query(URI.parse(location).query)
    code = FakeProvider.authorize(fp, params)
    cookie = conn.resp_cookies[@flow_cookie].value

    conn =
      build_conn()
      |> put_req_cookie(@flow_cookie, cookie)
      |> get("/auth/callback", %{"code" => code, "state" => params["state"]})

    {conn, %{"code" => code, "state" => params["state"], "nonce" => params["nonce"]}}
  end

  defp session_count,
    do: Sessions |> :sys.get_state() |> Map.fetch!(:sessions) |> :ets.info(:size)

  defp session_token(conn), do: get_session(conn, token_key("probe-token-for-the-key-name"))

  # 400, no session and one login_failed event. Gives the reason of the event.
  defp assert_login_failed(conn, events) do
    assert conn.status == 400
    assert conn.resp_body == "Bad Request"
    assert session_count() == 0, "a session was made in Auth.Sessions"
    assert session_token(conn) == nil, "the response has a session token"
    refute Enum.any?(events, &event?(&1, :login_success))
    assert [event] = Enum.filter(events, &event?(&1, :login_failed))
    assert [_, reason] = Regex.run(~r/\breason=:?([a-z][a-z0-9_]*)\s*\z/, event_text(event))
    reason
  end

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_oidc_paths_test_log_probe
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

  defp event?(event, name),
    do: Map.get(event.meta, :event) == name or event_text(event) =~ Atom.to_string(name)

  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  # Criterion 5. Each log event of the node counts.
  defp assert_no_secret_in_log(events, fp, logins) do
    secrets =
      [
        {"kid", "kid-do-not-log"},
        {"token", "token-do-not-log"},
        {"client secret", fp.client_secret}
      ] ++
        Enum.concat(logins) ++ Enum.concat(FakeProvider.issued_tokens(fp))

    for event <- events, {name, value} <- secrets do
      text = event_text(event) <> dump(event.msg) <> dump(event.meta)

      refute String.contains?(text, value),
             "the #{name} is in a log event of level #{event.level}"
    end
  end

  # -- criterion 3 ------------------------------------------------------------

  # `ms` is the clock value of the first load. The refresh limit counts from it.
  defp assert_loaded_at(ctx, ms) do
    hits = jwks_hits(ctx.fp)
    {:ok, cached} = Oidc.jwks()

    set_now(ctx, ms + @minute_ms - 1)
    assert Oidc.refresh_jwks_for_unknown_kid(Oidc, @token_kid) == {:ok, cached}
    assert jwks_hits(ctx.fp) == hits, "a refresh in the first minute sent a request"

    set_now(ctx, ms + @minute_ms)
    assert {:ok, _jwks} = Oidc.refresh_jwks_for_unknown_kid(Oidc, @token_kid)
    assert jwks_hits(ctx.fp) == hits + 1, "a refresh after one minute sent no request"
  end

  describe "the time of the first JWKS load (criterion 3)" do
    test "a refresh in the first minute uses the cache", ctx do
      set_now(ctx, 7_000)
      start_ready_worker(ctx)
      assert_loaded_at(ctx, 7_000)
    end

    # From the moment that ready?/1 gives true, this clock is 50 s later. Thus a
    # worker that notes the time after that moment has the wrong time.
    test "the worker notes it before ready?/1 gives true", ctx do
      clock = fn ->
        if now(ctx) == 0 and Oidc.ready?(), do: 50_000, else: now(ctx)
      end

      start_ready_worker(ctx, clock)
      assert_loaded_at(ctx, 0)
    end

    test "it is the time of the load that gave the keys, not of a failed load", ctx do
      test = self()

      FakeProvider.put_jwks_answer(ctx.fp, fn _body ->
        send(test, :failed_load)
        "not json"
      end)

      worker = start_worker(ctx)
      assert_receive :failed_load, @wait_ms
      set_now(ctx, 40_000)
      FakeProvider.put_jwks_answer(ctx.fp, & &1)
      wait_ready(worker)

      assert_loaded_at(ctx, 40_000)
    end

    test "it is not the start of a slow discovery", ctx do
      clock = ctx.clock

      FakeProvider.put_discovery(ctx.fp, fn doc ->
        :atomics.put(clock, 1, 30_000)
        doc
      end)

      start_ready_worker(ctx)
      assert_loaded_at(ctx, 30_000)
    end
  end

  # -- criterion 4: an unknown kid --------------------------------------------

  # The worker has the first key. The provider now signs with the token kid, and
  # a refresh is permitted.
  defp start_with_unknown_kid(ctx) do
    worker = start_ready_worker(ctx)
    FakeProvider.put_kids(ctx.fp, [@token_kid])
    set_now(ctx, @minute_ms)
    _ = probe_events()
    worker
  end

  defp kids(jwks) do
    {_, %{"keys" => keys}} = JOSE.JWK.to_map(jwks)
    Enum.map(keys, & &1["kid"])
  end

  describe "an ID token with an unknown kid (criterion 4)" do
    # The refresh gives a good key set that does not have the kid of the token.
    # The key material is that of the token: only the kid is different.
    test "the kid stays unknown after the refresh: 400 and no session", ctx do
      worker = start_with_unknown_kid(ctx)
      hits = jwks_hits(ctx.fp)

      FakeProvider.put_jwks_answer(ctx.fp, &String.replace(&1, @token_kid, @other_kid))
      {conn, login} = log_in(ctx.fp)
      events = probe_events()

      assert assert_login_failed(conn, events) == "no_matching_key_with_kid"
      assert jwks_hits(ctx.fp) == hits + 1, "the login did not cause one refresh"
      assert {:ok, jwks} = Oidc.jwks()
      assert kids(jwks) == [@other_kid], "the worker does not have the new key set"

      # In the same minute the next login causes no request.
      {conn, next_login} = log_in(ctx.fp)
      next_events = probe_events()
      assert assert_login_failed(conn, next_events) == "no_matching_key_with_kid"
      assert jwks_hits(ctx.fp) == hits + 1
      assert Process.whereis(Oidc) == worker

      assert_no_secret_in_log(events ++ next_events, ctx.fp, [login, next_login])
    end

    test "the refresh gives the kid, but another key signed the token: 400", ctx do
      start_with_unknown_kid(ctx)
      hits = jwks_hits(ctx.fp)

      FakeProvider.put_signing(ctx.fp, :wrong_key)
      {conn, login} = log_in(ctx.fp)
      events = probe_events()

      assert_login_failed(conn, events)
      assert jwks_hits(ctx.fp) == hits + 1
      assert {:ok, jwks} = Oidc.jwks()
      assert kids(jwks) == [@token_kid]
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    test "the refresh gives the key, but the nonce is wrong: 400", ctx do
      start_with_unknown_kid(ctx)
      hits = jwks_hits(ctx.fp)

      FakeProvider.put_id_token_claims(ctx.fp, &Map.put(&1, "nonce", "strange"))
      {conn, login} = log_in(ctx.fp)
      events = probe_events()

      assert_login_failed(conn, events)
      assert jwks_hits(ctx.fp) == hits + 1
      assert_no_secret_in_log(events, ctx.fp, [login])
    end
  end

  # -- criterion 4: no ID token -----------------------------------------------

  # A token endpoint that gives the good answer of RFC 6749, section 5.1, with no
  # ID token. The discovery document of the provider points to it.
  defp start_token_endpoint(fp) do
    answer = %{
      "access_token" => @access_token,
      "refresh_token" => @refresh_token,
      "token_type" => "Bearer",
      "expires_in" => 300,
      "scope" => "openid"
    }

    server =
      start_supervised!(
        {Bandit,
         plug: {__MODULE__.TokenEndpoint, {self(), Jason.encode!(answer)}},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}/token"
    FakeProvider.put_discovery(fp, &Map.put(&1, "token_endpoint", url))
  end

  describe "a token response with no ID token (criterion 4)" do
    test "the code exchange gives :token_error", ctx do
      start_token_endpoint(ctx.fp)
      start_ready_worker(ctx)
      flow = %{state: "s", nonce: "n", pkce_verifier: String.duplicate("v", 43)}
      config = Application.fetch_env!(:mqtt_lens, :oidc)

      assert Oidc.exchange_code(Oidc, "a-code", flow, config) == {:error, :token_error}
      assert_received {:token_request, "POST", "/token"}
    end

    test "the login fails with 400 and no session", ctx do
      start_token_endpoint(ctx.fp)
      worker = start_ready_worker(ctx)
      hits = jwks_hits(ctx.fp)
      _ = probe_events()

      {conn, login} = log_in(ctx.fp)
      events = probe_events()

      assert_received {:token_request, "POST", "/token"}
      assert assert_login_failed(conn, events) == "token_error"
      assert jwks_hits(ctx.fp) == hits
      assert Process.whereis(Oidc) == worker
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    # The access token alone is no proof of the identity.
    @tag oidc: %{"groups_source" => "userinfo"}
    test "with groups_source = userinfo there is no userinfo request", ctx do
      FakeProvider.put_userinfo(ctx.fp, [])
      start_token_endpoint(ctx.fp)
      start_ready_worker(ctx)
      _ = probe_events()

      {conn, login} = log_in(ctx.fp)
      events = probe_events()

      assert_received {:token_request, "POST", "/token"}
      assert assert_login_failed(conn, events) == "token_error"
      assert FakeProvider.hits(ctx.fp, :userinfo) == 0
      assert_no_secret_in_log(events, ctx.fp, [login])
    end
  end
end

defmodule MqttLens.Auth.OidcPathsTest.TokenEndpoint do
  @moduledoc false
  # Gives the same JSON body for each request and tells the test process.
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, {test, body}) do
    send(test, {:token_request, conn.method, conn.request_path})

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> Plug.Conn.send_resp(200, body)
  end
end

defmodule MqttLens.Auth.OidcPathsTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
