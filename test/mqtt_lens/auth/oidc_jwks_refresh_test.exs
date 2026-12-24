defmodule MqttLens.Auth.OidcJwksRefreshTest do
  @moduledoc """
  The JWKS refresh for an unknown `kid` in `GET /auth/callback`, when the
  provider is slow or the refresh fails (ml-y05.35.1.6).

  Specs: features/oidc-login.md ("Discovery at startup", "Login flow" step 2 and
  the table of callback results), architecture/observability.md (never-logged
  values).

  The contract that these tests use:

    * The callback calls the worker one time for a refresh. The call has an
      explicit time limit. The limit is the limit of one provider request of the
      worker and a margin of 1 s to 2 s (time for the answer of the worker).
    * `MqttLens.Auth.Oidc.start_link/1` has the new option
      `:request_timeout_ms`: the limit of each provider request of the worker
      (discovery and JWKS). The default is the limit in `request_opts/1` (10 s).
      The limit of the call comes from this value. Production does not set the
      option. It lets the tests see a request with no answer without a wait of
      10 s.
    * A refresh that fails does not end the callback process. The answer is 400
      with one `login_failed` event (the reason is an atom), or 503 with no
      `login_failed` event (as for a provider that is not ready). The tests
      accept both, because the task permits both.

  "No answer in the limit" has two cases. The provider does not answer the
  request of the worker, or the worker does not answer the call.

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

  # The provider starts to sign with this key. The text is easy to find in a log.
  @new_kid "new-kid-do-not-log-4b1d"

  # More than the default limit of GenServer.call (5 s), less than 10 s.
  @slow_answer_ms 5_500
  # A test provider never holds a request longer than this.
  @max_hold_ms 8_000

  # The short request limit, and the limit for the answer of the callback then.
  # It is less than 5 s, so the default limit of GenServer.call is not enough.
  @short_request_ms 500
  @short_answer_ms 4_500

  # The limit of each other wait. A wait ends at once when its condition is true.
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
  #   worker: keyword - more start options of the worker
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

    # The worker counts the 60 s of the refresh limit with this clock.
    clock = :atomics.new(1, signed: true)

    opts = [
      issuer: fp.issuer,
      insecure_http_issuer: true,
      backoff: {10, 50},
      clock: fn -> :atomics.get(clock, 1) end
    ]

    # :temporary - a worker that a test stops does not come back.
    worker =
      start_supervised!(
        Supervisor.child_spec({Oidc, opts ++ (ctx[:worker] || [])}, restart: :temporary)
      )

    wait_ready(Oidc, @wait_ms)

    # From here on, the provider has a new key and a refresh is permitted.
    FakeProvider.put_kids(fp, [@new_kid])
    :atomics.put(clock, 1, 61_000)
    _ = probe_events(0)

    %{fp: fp, worker: worker, jwks_hits: FakeProvider.hits(fp, :jwks)}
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

  # The worker can show ready? before it notes the load time. The
  # :sys.get_state/1 call returns after that (see `MqttLens.Auth.OidcTest`).
  defp wait_ready(name, timeout) do
    wait_until(fn -> Oidc.ready?(name) end, timeout)
    _ = :sys.get_state(name)
    :ok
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

  # -- provider helpers -------------------------------------------------------

  # The provider holds each JWKS request. The test gets {:jwks_request, pid} and
  # ends the hold with release/1.
  defp hold_jwks(fp) do
    test = self()

    FakeProvider.put_jwks_answer(fp, fn body ->
      send(test, {:jwks_request, self()})

      receive do
        :release -> body
      after
        @max_hold_ms -> body
      end
    end)
  end

  defp await_jwks_request do
    assert_receive {:jwks_request, pid}, @wait_ms
    pid
  end

  defp release(request), do: send(request, :release)

  # -- login helpers ----------------------------------------------------------

  # GET /auth/login and the login at the provider.
  defp start_login(fp) do
    conn = get(build_conn(), "/auth/login")
    assert [location] = get_resp_header(conn, "location")
    params = URI.decode_query(URI.parse(location).query)

    %{
      cookie: conn.resp_cookies[@flow_cookie].value,
      state: params["state"],
      code: FakeProvider.authorize(fp, params)
    }
  end

  # Gives the conn of the answer, or {:exit, reason} when the callback process
  # exits (the user then gets a 500 page).
  defp callback(login) do
    build_conn()
    |> put_req_cookie(@flow_cookie, login.cookie)
    |> get("/auth/callback", %{"code" => login.code, "state" => login.state})
  catch
    :exit, reason -> {:exit, reason}
  end

  defp timed(fun) do
    t0 = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - t0}
  end

  defp answer({:exit, reason}), do: flunk("the callback process exits: #{inspect(reason)}")
  defp answer(%Plug.Conn{} = conn), do: conn

  defp session_count,
    do: Sessions |> :sys.get_state() |> Map.fetch!(:sessions) |> :ets.info(:size)

  defp session_token(conn), do: get_session(conn, token_key("probe-token-for-the-key-name"))

  defp assert_logged_in(result) do
    conn = answer(result)
    assert conn.status in [302, 303], "expected a login, got #{conn.status}"
    assert get_resp_header(conn, "location") == ["/"]
    assert token = session_token(conn), "no session token in the response"
    assert {:ok, %{sub: "user-1"}} = Sessions.lookup(token)
  end

  # Criterion 2: the answer of a failed login, or of a provider that is not ready.
  defp assert_login_refused(result, events) do
    conn = answer(result)
    failed = Enum.filter(events, &event?(&1, :login_failed))

    case conn.status do
      400 ->
        assert [event] = failed, "expected one login_failed event, got #{length(failed)}"
        assert [_, _reason] = Regex.run(~r/\breason=:?([a-z][a-z0-9_]*)\s*\z/, event_text(event))

      503 ->
        assert failed == [], "a provider that is not ready gives no login_failed event"

      status ->
        flunk("expected 400 or 503, got #{status}")
    end

    refute Enum.any?(events, &event?(&1, :login_success))
    assert session_count() == 0, "a session was made in Auth.Sessions"
    assert session_token(conn) == nil, "the response has a session token"
  end

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_oidc_jwks_refresh_test_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  defp probe_events(wait \\ 200, acc \\ []) do
    receive do
      {:log_probe, event} -> probe_events(wait, [event | acc])
    after
      wait -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp event_text(%{msg: {:report, report}}), do: dump(report)
  defp event_text(%{msg: {format, args}}), do: dump({format, args})

  defp event?(event, name),
    do: Map.get(event.meta, :event) == name or event_text(event) =~ Atom.to_string(name)

  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  # Criterion 5. Each log event of the node counts, also the report of a process
  # that crashes.
  defp assert_no_secret_in_log(events, fp, logins) do
    issued = FakeProvider.issued_tokens(fp)
    assert issued != [], "the provider sent no token, so this check has no value"

    secrets =
      [{"kid", @new_kid}] ++
        Enum.map(logins, &{"code", &1.code}) ++
        for(tokens <- issued, {name, value} <- tokens, do: {name, value})

    for event <- events, {name, value} <- secrets do
      text = event_text(event) <> dump(event.msg) <> dump(event.meta)

      refute String.contains?(text, value),
             "the #{name} is in a log event of level #{event.level}"
    end
  end

  # -- criterion 1 ------------------------------------------------------------

  describe "a slow jwks_uri (criterion 1)" do
    # The only test with a long wait: it uses the real default limits.
    test "an answer after more than 5 s gives a login with the new key", ctx do
      FakeProvider.put_jwks_answer(ctx.fp, fn body ->
        Process.sleep(@slow_answer_ms)
        body
      end)

      login = start_login(ctx.fp)
      {result, elapsed} = timed(fn -> callback(login) end)
      events = probe_events()

      assert_logged_in(result)
      assert elapsed >= @slow_answer_ms
      assert FakeProvider.hits(ctx.fp, :jwks) == ctx.jwks_hits + 1
      refute Enum.any?(events, &event?(&1, :login_failed))
      assert_no_secret_in_log(events, ctx.fp, [login])
    end
  end

  # -- criterion 2 ------------------------------------------------------------

  describe "a refresh that fails (criterion 2)" do
    # As before this task: the cached keys stay, and the login fails with 400.
    test "the provider gives an answer that is not JSON", ctx do
      FakeProvider.put_jwks_answer(ctx.fp, fn _body -> "not json" end)
      login = start_login(ctx.fp)
      result = callback(login)
      events = probe_events()

      assert answer(result).status == 400
      assert_login_refused(result, events)
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    @tag worker: [request_timeout_ms: @short_request_ms]
    test "the provider does not answer in the request limit", ctx do
      hold_jwks(ctx.fp)
      login = start_login(ctx.fp)
      {result, elapsed} = timed(fn -> callback(login) end)
      release(await_jwks_request())
      events = probe_events()

      assert_login_refused(result, events)
      assert elapsed < @short_answer_ms, "the answer came after #{elapsed} ms"
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    @tag worker: [request_timeout_ms: @short_request_ms]
    test "the worker does not answer in the limit of the call", ctx do
      login = start_login(ctx.fp)
      :ok = :sys.suspend(ctx.worker)
      {result, elapsed} = timed(fn -> callback(login) end)
      :ok = :sys.resume(ctx.worker)
      events = probe_events()

      assert_login_refused(result, events)
      assert elapsed < @short_answer_ms, "the answer came after #{elapsed} ms"
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    test "the worker is killed during the call", ctx do
      hold_jwks(ctx.fp)
      login = start_login(ctx.fp)
      task = Task.async(fn -> callback(login) end)

      request = await_jwks_request()
      Process.exit(ctx.worker, :kill)
      result = Task.await(task, @wait_ms)
      release(request)
      events = probe_events()

      assert_login_refused(result, events)
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    # oidcc raises for this JSON object, so the worker crashes during the call.
    test "the worker gets a document that is not a key set", ctx do
      FakeProvider.put_jwks_answer(ctx.fp, fn _body -> ~s({"keys":"none"}) end)
      login = start_login(ctx.fp)
      result = callback(login)
      events = probe_events()

      assert_login_refused(result, events)
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    # The worker stops between the ready check and the call: the callback still
    # sees the data of the worker. A copy of its table makes this moment.
    test "the worker is not there, but its data is", ctx do
      login = start_login(ctx.fp)
      data = :ets.tab2list(Oidc)
      :ok = stop_supervised(Oidc)
      Oidc = :ets.new(Oidc, [:named_table, :protected])
      true = :ets.insert(Oidc, data)

      result = callback(login)
      events = probe_events()

      assert_login_refused(result, events)
      assert FakeProvider.hits(ctx.fp, :jwks) == ctx.jwks_hits
      assert_no_secret_in_log(events, ctx.fp, [login])
    end

    test "the worker stops before the refresh: 503, as for a provider that is not ready", ctx do
      FakeProvider.put_token_delay(ctx.fp, 500)
      login = start_login(ctx.fp)
      task = Task.async(fn -> callback(login) end)

      wait_until(fn -> FakeProvider.hits(ctx.fp, :token) == 1 end)
      :ok = stop_supervised(Oidc)
      result = Task.await(task, @wait_ms)
      events = probe_events()

      assert answer(result).status == 503
      assert_login_refused(result, events)
      assert_no_secret_in_log(events, ctx.fp, [login])
    end
  end

  # -- criterion 3 ------------------------------------------------------------

  describe "the limit of the refresh call (criterion 3)" do
    # The limit that the refresh really gives to the call. GenServer.call/3 and
    # :gen_server.call/3 both go through :gen.call/4. The provider answers at
    # once, so these tests do not wait.
    defp call_limit(worker) do
      task =
        Task.async(fn ->
          receive do: (:go -> :ok)
          Oidc.refresh_jwks_for_unknown_kid(Oidc, @new_kid)
        end)

      session = :trace.session_create(:oidc_jwks_refresh_test, self(), [])
      1 = :trace.process(session, task.pid, true, [:call])
      1 = :trace.function(session, {:gen, :call, 4}, true, [:local])
      send(task.pid, :go)
      assert {:ok, _jwks} = Task.await(task, @wait_ms)

      assert_receive {:trace, _pid, :call, {:gen, :call, [server, :"$gen_call", _request, limit]}}
                     when server in [worker, Oidc],
                     @wait_ms

      :trace.session_destroy(session)
      assert is_integer(limit), "the call has no time limit"
      limit
    end

    test "with the default values it is longer than the request limit", ctx do
      %{timeout: request_ms} =
        Oidc.request_opts(%{issuer: ctx.fp.issuer, insecure_http_issuer: true})

      assert request_ms == 10_000
      assert call_limit(ctx.worker) >= request_ms + 1_000
    end

    # No second number: another request limit gives another call limit.
    @tag worker: [request_timeout_ms: 30_000]
    test "it follows the request limit of the worker", ctx do
      assert call_limit(ctx.worker) >= 31_000
    end
  end

  # -- criterion 4 ------------------------------------------------------------

  describe "two callbacks at the same time (criterion 4)" do
    test "cause one request to jwks_uri, and both users are logged in", ctx do
      hold_jwks(ctx.fp)
      logins = [start_login(ctx.fp), start_login(ctx.fp)]
      tasks = Enum.map(logins, fn login -> Task.async(fn -> callback(login) end) end)

      request = await_jwks_request()
      wait_until(fn -> length(FakeProvider.issued_tokens(ctx.fp)) == 2 end)
      # Time for the second callback to ask for the refresh too.
      Process.sleep(300)
      release(request)

      # A second request would also be held. Do not let it wait for the limit.
      FakeProvider.put_jwks_answer(ctx.fp, & &1)
      results = Task.await_many(tasks, 2 * @wait_ms)
      events = probe_events()

      Enum.each(results, &assert_logged_in/1)
      assert session_count() == 2
      assert FakeProvider.hits(ctx.fp, :jwks) == ctx.jwks_hits + 1
      assert_no_secret_in_log(events, ctx.fp, logins)
    end
  end
end

defmodule MqttLens.Auth.OidcJwksRefreshTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
