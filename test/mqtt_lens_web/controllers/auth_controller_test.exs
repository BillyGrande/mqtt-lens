defmodule MqttLensWeb.AuthControllerTest do
  @moduledoc """
  `GET /auth/login` and `GET /auth/callback` (ml-afc.7).

  Specs: features/oidc-login.md ("Login flow" steps 1 and 2, "Group claim
  values", "Discovery at startup"), features/authorization.md (Scope at
  login, `roles_for_groups/2`), features/routes.md,
  architecture/observability.md (login events, never-logged values),
  architecture/testing.md (Auth row).

  The contract that these tests use:

    * The controller reads the checked OIDC config from the app env key
      `:oidc` (the map of `MqttLens.Config.Oidc.load!/2`) and the roles
      from the app env key `:roles` (a list of `MqttLens.Authz.Role`), as
      `config/runtime.exs` puts them in prod.
    * The provider worker is `MqttLens.Auth.Oidc` with its default name.
      The tests start it against `MqttLens.Auth.FakeProvider`.
    * The flow cookie `__Host-mlens-flow` holds the flow ID of
      `MqttLens.Auth.Flows` (`Flows.take/1` with the cookie value gives the
      flow).
    * The session cookie holds the session token under the key that
      `MqttLensWeb.Auth.log_in/2` uses (`token_key/1` of ConnCase).
    * A log event has its name in the metadata key `:event` or in the text.

  The test browser is `Phoenix.ConnTest`; the provider login page is
  `FakeProvider.authorize/2` with the query parameters of the redirect.

  Not async: the tests change app env keys, replace `Auth.Sessions` and
  `Auth.Flows`, start the worker under its default name, set the Logger
  level to `:info` (the prod level) and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Flows
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig
  alias Plug.Session.COOKIE

  @moduletag :tmp_dir
  @moduletag :capture_log

  @flow_cookie "__Host-mlens-flow"
  @session_cookie "__Host-mlens"
  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @redirect_uri "https://mqtt-lens.example.org/auth/callback"
  @dev_group "/mqtt-lens/dev"
  @ops_group "/mqtt-lens/ops"

  # -- setup ------------------------------------------------------------------

  # Tags:
  #   oidc: map             - more [oidc] keys for MqttLens.Config.Oidc.load!/2
  #   auth_methods: list    - token_endpoint_auth_methods_supported of discovery
  #   no_worker: true       - do not start the provider worker
  #   sessions: keyword     - start options of the test Auth.Sessions
  #   flows: keyword        - start options of the test Auth.Flows
  setup ctx do
    keep_env([:oidc, :roles])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)
    attach_log_probe()

    fp = FakeProvider.start!()

    if methods = ctx[:auth_methods] do
      FakeProvider.put_discovery(
        fp,
        &Map.put(&1, "token_endpoint_auth_methods_supported", methods)
      )
    end

    config = oidc_config(ctx, fp, ctx[:oidc] || %{})
    Application.put_env(:mqtt_lens, :oidc, config)
    Application.put_env(:mqtt_lens, :roles, roles())

    start_test_sessions(ctx[:sessions] || [])
    start_test_flows(ctx[:flows] || [])

    unless ctx[:no_worker] do
      start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
      :ok = wait_until(fn -> Oidc.ready?() end)
    end

    # Drop the log events of the setup.
    _ = probe_events(0)

    %{fp: fp, config: config}
  end

  defp keep_env(keys) do
    old = for key <- keys, into: %{}, do: {key, Application.fetch_env(:mqtt_lens, key)}

    on_exit(fn -> Enum.each(old, &restore_env/1) end)
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:mqtt_lens, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:mqtt_lens, key)

  defp oidc_config(ctx, fp, extra) do
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, fp.client_secret <> "\n")

    table =
      Map.merge(
        %{
          "issuer" => fp.issuer,
          "insecure_http_issuer" => true,
          "client_id" => fp.client_id,
          "client_secret_file" => secret_file,
          "scopes" => ["openid", "groups"]
        },
        extra
      )

    OidcConfig.load!(%{"oidc" => table}, @endpoint_url)
  end

  defp roles do
    {:ok, viewer} =
      Role.new(%{
        "name" => "viewer",
        "groups" => [@dev_group],
        "allow" => ["plant/#"],
        "deny" => ["plant/secret/#"]
      })

    {:ok, ops} =
      Role.new(%{"name" => "ops", "groups" => [@ops_group], "allow" => ["ops/#"], "deny" => []})

    [viewer, ops]
  end

  # Replaces the application child Auth.Flows (as start_test_sessions/1 does
  # for Auth.Sessions). The application child comes back at the end.
  defp start_test_flows(opts) do
    case Supervisor.terminate_child(MqttLens.Supervisor, Flows) do
      :ok -> on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, Flows) end)
      {:error, :not_found} -> :ok
    end

    start_supervised!({Flows, opts})
  end

  defp wait_until(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        :timeout

      true ->
        Process.sleep(10)
        do_wait_until(fun, deadline)
    end
  end

  # -- flow helpers -----------------------------------------------------------

  defp challenge(verifier),
    do: :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

  defp location(conn) do
    assert conn.status in [302, 303], "expected a redirect, got #{conn.status}"
    assert [location] = get_resp_header(conn, "location")
    location
  end

  # GET /auth/login. Returns the redirect parameters and the flow cookie value.
  defp start_login(conn \\ build_conn()) do
    conn = get(conn, "/auth/login")
    location = location(conn)
    uri = URI.parse(location)

    %{
      conn: conn,
      uri: uri,
      params: URI.decode_query(uri.query || ""),
      cookie: conn.resp_cookies[@flow_cookie][:value]
    }
  end

  # The browser comes back to GET /auth/callback. Options: :code, :state,
  # :cookie (nil = no cookie), :conn.
  defp callback(login, fp, opts \\ []) do
    code = Keyword.get_lazy(opts, :code, fn -> FakeProvider.authorize(fp, login.params) end)
    state = Keyword.get(opts, :state, login.params["state"])
    cookie = Keyword.get(opts, :cookie, login.cookie)
    conn = Keyword.get(opts, :conn, build_conn())

    conn = if cookie, do: put_req_cookie(conn, @flow_cookie, cookie), else: conn
    params = for {k, v} <- [{"code", code}, {"state", state}], v != nil, into: %{}, do: {k, v}

    get(conn, "/auth/callback", params)
  end

  defp full_login(fp, opts \\ []) do
    login = start_login()
    {login, callback(login, fp, opts)}
  end

  defp set_cookie_header(conn, name) do
    headers = get_resp_header(conn, "set-cookie")
    assert [header] = Enum.filter(headers, &String.starts_with?(&1, name <> "="))
    header
  end

  defp cookie_attrs(header) do
    header
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> tl()
    |> Enum.map(&String.downcase/1)
  end

  # -- session helpers --------------------------------------------------------

  defp table_size(server, key),
    do: server |> :sys.get_state() |> Map.fetch!(key) |> :ets.info(:size)

  defp session_count, do: table_size(Sessions, :sessions)
  defp flow_count, do: table_size(Flows, :flows)

  defp session_tables_dump do
    state = :sys.get_state(Sessions)

    [state.sessions, state.by_sub]
    |> Enum.map(&:ets.tab2list/1)
    |> :erlang.term_to_binary()
  end

  defp session_key, do: token_key("probe-token-for-the-key-name")

  # The session token in the response (from the conn session and from the
  # decoded __Host-mlens cookie), or nil.
  defp session_token(conn) do
    from_conn = conn.private[:plug_session] && get_session(conn, session_key())

    from_cookie =
      case conn.resp_cookies[@session_cookie] do
        %{value: value} when is_binary(value) ->
          Map.get(decode_cookie(conn, value), session_key())

        _ ->
          nil
      end

    from_conn || from_cookie
  end

  defp decode_cookie(conn, value) do
    opts =
      MqttLensWeb.Endpoint.session_options()
      |> Keyword.delete(:store)
      |> COOKIE.init()

    case COOKIE.get(conn, value, opts) do
      {_sid, %{} = term} -> term
      _ -> %{}
    end
  end

  defp assert_no_session(conn) do
    assert session_count() == 0, "a session was made in Auth.Sessions"
    assert session_token(conn) == nil, "the response has a session token"
  end

  defp assert_logged_in(conn) do
    assert location(conn) == "/"
    assert token = session_token(conn), "no session token in the response"
    assert {:ok, session} = Sessions.lookup(token)
    {token, session}
  end

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_auth_controller_test_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  defp probe_events(wait \\ 100, acc \\ []) do
    receive do
      {:log_probe, event} -> probe_events(wait, [event | acc])
    after
      wait -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp event_text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  defp event_text(%{msg: {format, args}}) do
    format |> :io_lib.format(args) |> IO.chardata_to_string()
  rescue
    _ -> inspect({format, args}, limit: :infinity)
  end

  defp event_dump(event) do
    event_text(event) <>
      inspect(event.msg, limit: :infinity, printable_limit: :infinity) <>
      inspect(event.meta, limit: :infinity, printable_limit: :infinity)
  end

  defp event?(event, name),
    do: Map.get(event.meta, :event) == name or event_text(event) =~ Atom.to_string(name)

  defp events_named(events, name), do: Enum.filter(events, &event?(&1, name))

  defp assert_event(events, name) do
    found = events_named(events, name)
    assert found != [], "no #{name} log event in: #{inspect(Enum.map(events, &event_text/1))}"
    found
  end

  defp refute_event(events, name) do
    assert events_named(events, name) == [], "unexpected #{name} log event"
  end

  defp refute_in(text, values) do
    for value <- values, is_binary(value) and value != "" do
      refute String.contains?(text, value),
             "a secret value is in the log: #{String.slice(text, 0, 2_000)}"
    end
  end

  # -- criterion 1: GET /auth/login -------------------------------------------

  describe "GET /auth/login (criterion 1)" do
    test "redirects to the authorization_endpoint from discovery", %{fp: fp} do
      login = start_login()
      endpoint = URI.parse(FakeProvider.default_discovery(fp.issuer)["authorization_endpoint"])

      assert {login.uri.scheme, login.uri.host, login.uri.port, login.uri.path} ==
               {endpoint.scheme, endpoint.host, endpoint.port, endpoint.path}
    end

    test "sends response_type=code", do: assert(start_login().params["response_type"] == "code")

    test("sends client_id", %{fp: fp},
      do: assert(start_login().params["client_id"] == fp.client_id)
    )

    test "sends the redirect_uri of the config" do
      assert start_login().params["redirect_uri"] == @redirect_uri
    end

    test "sends scope = the configured scopes" do
      assert start_login().params["scope"] |> String.split(" ") == ["openid", "groups"]
    end

    @tag oidc: %{"scopes" => ["openid", "profile", "email"]}
    test "sends other configured scopes" do
      assert start_login().params["scope"] |> String.split(" ") == ["openid", "profile", "email"]
    end

    test "sends the state and the nonce of the flow" do
      login = start_login()

      assert {:ok, flow} = Flows.take(login.cookie)
      assert login.params["state"] == flow.state
      assert login.params["nonce"] == flow.nonce
    end

    test "state and nonce are 256 bit and new for each login" do
      a = start_login()
      b = start_login()

      for login <- [a, b], key <- ["state", "nonce"] do
        assert {:ok, bytes} = Base.url_decode64(login.params[key], padding: false)
        assert byte_size(bytes) == 32
      end

      refute a.params["state"] == b.params["state"]
      refute a.params["nonce"] == b.params["nonce"]
      refute a.params["state"] == a.params["nonce"]
    end

    test "sends code_challenge = S256 of the flow verifier and code_challenge_method=S256" do
      login = start_login()

      assert login.params["code_challenge_method"] == "S256"
      assert {:ok, flow} = Flows.take(login.cookie)
      assert login.params["code_challenge"] == challenge(flow.pkce_verifier)
      refute login.params["code_challenge"] == flow.pkce_verifier
    end

    test "makes one flow in Auth.Flows" do
      assert flow_count() == 0
      _ = start_login()
      assert flow_count() == 1
    end

    test "sets __Host-mlens-flow = flow ID with HttpOnly, Secure, SameSite=Lax, Path=/, Max-Age=300" do
      login = start_login()

      assert is_binary(login.cookie)
      assert {:ok, _flow} = Flows.take(login.cookie)

      attrs = login.conn |> set_cookie_header(@flow_cookie) |> cookie_attrs()
      assert "httponly" in attrs
      assert "secure" in attrs
      assert "samesite=lax" in attrs
      assert "path=/" in attrs
      assert "max-age=300" in attrs
      refute Enum.any?(attrs, &String.starts_with?(&1, "domain"))
    end

    test "makes no session" do
      login = start_login()
      assert_no_session(login.conn)
    end
  end

  # -- criterion 2: 503 -------------------------------------------------------

  describe "GET /auth/login gives 503 (criterion 2)" do
    @tag flows: [max_flows: 0]
    test "when Auth.Flows is full" do
      conn = get(build_conn(), "/auth/login")

      assert conn.status == 503
      assert get_resp_header(conn, "location") == []
      refute Map.has_key?(conn.resp_cookies, @flow_cookie)
    end

    @tag no_worker: true
    test "when the provider is not ready, with no flow and no request to the provider", %{
      fp: fp
    } do
      conn = get(build_conn(), "/auth/login")

      assert conn.status == 503
      assert get_resp_header(conn, "location") == []
      refute Map.has_key?(conn.resp_cookies, @flow_cookie)
      assert flow_count() == 0
      assert FakeProvider.hits(fp, :token) == 0
    end

    @tag no_worker: true
    test "GET /auth/callback also gives 503 when the provider is not ready", %{fp: fp} do
      {:ok, flow_id, flow} = Flows.put(%{})

      conn =
        build_conn()
        |> put_req_cookie(@flow_cookie, flow_id)
        |> get("/auth/callback", %{"code" => "some-code", "state" => flow.state})

      assert conn.status == 503
      assert FakeProvider.hits(fp, :token) == 0
      assert_no_session(conn)
    end
  end

  # -- criterion 3: the flow on the callback ----------------------------------

  describe "GET /auth/callback: the flow (criterion 3)" do
    test "deletes the flow (one use)", %{fp: fp} do
      {login, conn} = full_login(fp)

      assert_logged_in(conn)
      assert {:error, _} = Flows.take(login.cookie)
      assert flow_count() == 0
    end

    test "a second callback with the same flow gives 400 and makes no session", %{fp: fp} do
      {login, conn} = full_login(fp)
      assert_logged_in(conn)
      assert session_count() == 1

      again = callback(login, fp)

      assert again.status == 400
      assert session_count() == 1
      assert session_token(again) == nil
      assert length(FakeProvider.token_requests(fp)) == 1
    end

    test "a missing flow cookie gives 400 and makes no session", %{fp: fp} do
      login = start_login()
      conn = callback(login, fp, cookie: nil)

      assert conn.status == 400
      assert_no_session(conn)
      assert FakeProvider.hits(fp, :token) == 0
    end

    test "an unknown flow cookie gives 400 and makes no session", %{fp: fp} do
      login = start_login()
      unknown = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      conn = callback(login, fp, cookie: unknown)

      assert conn.status == 400
      assert_no_session(conn)
      assert FakeProvider.hits(fp, :token) == 0
    end

    test "a wrong state gives 400, the log event login_failed, and no token request", %{
      fp: fp
    } do
      login = start_login()
      wrong = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      conn = callback(login, fp, state: wrong)

      assert conn.status == 400
      assert_no_session(conn)
      assert FakeProvider.hits(fp, :token) == 0
      assert_event(probe_events(), :login_failed)
    end

    test "a wrong state also uses up the flow", %{fp: fp} do
      login = start_login()
      conn = callback(login, fp, state: login.params["state"] <> "x")
      assert conn.status == 400

      again = callback(login, fp)
      assert again.status == 400
      assert_no_session(again)
    end

    test "a state with one changed character gives 400", %{fp: fp} do
      login = start_login()
      state = login.params["state"]
      last = if String.ends_with?(state, "A"), do: "B", else: "A"
      wrong = String.slice(state, 0, byte_size(state) - 1) <> last

      conn = callback(login, fp, state: wrong)

      assert conn.status == 400
      assert_no_session(conn)
    end

    test "a missing state gives 400", %{fp: fp} do
      login = start_login()
      conn = callback(login, fp, state: nil)

      assert conn.status == 400
      assert_no_session(conn)
    end

    test "a missing code gives an error and no session", %{fp: fp} do
      login = start_login()
      conn = callback(login, fp, code: nil)

      assert conn.status >= 400
      assert_no_session(conn)
    end
  end

  # -- criterion 4: the code exchange -----------------------------------------

  describe "GET /auth/callback: the code exchange (criterion 4)" do
    test "sends the code, the PKCE verifier and the redirect_uri to the token_endpoint", %{
      fp: fp
    } do
      login = start_login()
      code = FakeProvider.authorize(fp, login.params)
      conn = callback(login, fp, code: code)

      assert_logged_in(conn)
      assert [request] = FakeProvider.token_requests(fp)
      assert request.params["grant_type"] == "authorization_code"
      assert request.params["code"] == code
      assert request.params["redirect_uri"] == @redirect_uri
      assert challenge(request.params["code_verifier"]) == login.params["code_challenge"]
    end

    test "uses client_secret_basic (selected from discovery)", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert_logged_in(conn)
      assert [%{auth: :client_secret_basic, secret_ok: true}] = FakeProvider.token_requests(fp)
    end

    @tag auth_methods: ["client_secret_post"]
    test "uses client_secret_post when discovery lists only that method", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert_logged_in(conn)
      assert [%{auth: :client_secret_post, secret_ok: true}] = FakeProvider.token_requests(fp)
    end

    test "an error of the token endpoint gives no session and login_failed", %{fp: fp} do
      login = start_login()
      # A code that the provider did not issue.
      conn = callback(login, fp, code: "not-a-code-of-the-provider")

      assert conn.status >= 400
      assert_no_session(conn)
      assert_event(probe_events(), :login_failed)
    end
  end

  # -- criterion 5: ID token checks through the callback ----------------------

  @refusals [
    :bad_signature,
    :changed_payload,
    :alg_none,
    :alg_hs256,
    :iss_other,
    :aud_without_client_id,
    :azp_other,
    :exp_past,
    :iat_future,
    :nonce_other
  ]

  defp refuse(:bad_signature, fp), do: FakeProvider.put_signing(fp, :wrong_key)
  defp refuse(:changed_payload, fp), do: FakeProvider.put_signing(fp, :tampered)
  defp refuse(:alg_none, fp), do: FakeProvider.put_signing(fp, "none")
  defp refuse(:alg_hs256, fp), do: FakeProvider.put_signing(fp, "HS256")

  defp refuse(:iss_other, fp),
    do: FakeProvider.put_id_token_claims(fp, &Map.put(&1, "iss", fp.issuer <> "-other"))

  defp refuse(:aud_without_client_id, fp),
    do: FakeProvider.put_id_token_claims(fp, &Map.put(&1, "aud", ["other-client"]))

  defp refuse(:azp_other, fp),
    do: FakeProvider.put_id_token_claims(fp, &Map.put(&1, "azp", "other-client"))

  defp refuse(:exp_past, fp),
    do:
      FakeProvider.put_id_token_claims(
        fp,
        &Map.put(&1, "exp", System.system_time(:second) - 120)
      )

  defp refuse(:iat_future, fp),
    do:
      FakeProvider.put_id_token_claims(
        fp,
        &Map.put(&1, "iat", System.system_time(:second) + 120)
      )

  defp refuse(:nonce_other, fp),
    do: FakeProvider.put_id_token_claims(fp, &Map.put(&1, "nonce", "not-the-flow-nonce"))

  describe "GET /auth/callback: a refused ID token makes no session (criterion 5)" do
    for name <- @refusals do
      test "#{name}", %{fp: fp} do
        refuse(unquote(name), fp)

        {_login, conn} = full_login(fp)

        assert conn.status >= 400, "expected an error page, got #{conn.status}"
        assert get_resp_header(conn, "location") == []
        assert_no_session(conn)

        events = probe_events()
        assert_event(events, :login_failed)
        refute_event(events, :login_success)
      end
    end

    test "exp and iat inside the 60 s skew are accepted", %{fp: fp} do
      now = System.system_time(:second)

      FakeProvider.put_id_token_claims(
        fp,
        &Map.merge(&1, %{"exp" => now - 30, "iat" => now + 30})
      )

      {_login, conn} = full_login(fp)
      assert_logged_in(conn)
    end
  end

  # -- criterion 6: groups from the ID token ----------------------------------

  defp bad_groups(:number), do: 42
  defp bad_groups(:map), do: %{"g" => @dev_group}
  defp bad_groups(:list_with_a_number), do: [@dev_group, 1]
  defp bad_groups(:list_with_a_null), do: [@dev_group, nil]

  describe "GET /auth/callback: groups from the ID token (criterion 6)" do
    test "a list of strings gives groups", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", [@dev_group, "/x"]))

      {_login, conn} = full_login(fp)
      {_token, session} = assert_logged_in(conn)
      assert session.roles == ["viewer"]
    end

    test "one string gives groups", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", @dev_group))

      {_login, conn} = full_login(fp)
      {_token, session} = assert_logged_in(conn)
      assert session.roles == ["viewer"]
    end

    for name <- [:number, :map, :list_with_a_number, :list_with_a_null] do
      test "a #{name} gives no groups (403, no session)", %{fp: fp} do
        value = bad_groups(unquote(name))
        FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", value))

        {_login, conn} = full_login(fp)

        assert conn.status == 403
        assert_no_session(conn)
      end
    end

    test "a missing claim gives no groups (403, no session)", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.delete(&1, "groups"))

      {_login, conn} = full_login(fp)

      assert conn.status == 403
      assert_no_session(conn)
    end

    @tag oidc: %{"groups_claim" => "https://example.org/groups"}
    test "the groups come from the configured groups_claim only", %{fp: fp} do
      FakeProvider.put_id_token_claims(
        fp,
        &Map.merge(&1, %{"groups" => ["/no-role"], "https://example.org/groups" => [@ops_group]})
      )

      {_login, conn} = full_login(fp)
      {_token, session} = assert_logged_in(conn)
      assert session.roles == ["ops"]
    end

    @tag oidc: %{"groups_claim" => "https://example.org/groups"}
    test "the default claim is not used when another groups_claim is configured", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert conn.status == 403
      assert_no_session(conn)
    end

    test "group values are compared exactly (case-sensitive)", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", [String.upcase(@dev_group)]))

      {_login, conn} = full_login(fp)

      assert conn.status == 403
      assert_no_session(conn)
    end
  end

  # -- criterion 7: no role ---------------------------------------------------

  describe "GET /auth/callback: no role (criterion 7)" do
    setup %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", ["/not-a-role-group"]))
      :ok
    end

    test "gives the 403 page", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert html_response(conn, 403)
    end

    test "makes no session in Auth.Sessions and no session token in the cookie", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert conn.status == 403
      assert_no_session(conn)
    end

    test "logs login_denied with sub, groups and reason", %{fp: fp} do
      {_login, _conn} = full_login(fp)

      events = probe_events()
      assert [event | _] = assert_event(events, :login_denied)
      dump = event_dump(event)
      assert dump =~ "user-1"
      assert dump =~ "/not-a-role-group"
      refute_event(events, :login_success)
    end

    test "the 403 page is generic: no user data and no group values", %{fp: fp} do
      {_login, conn} = full_login(fp)
      body = html_response(conn, 403)

      for value <- ["user-1", "alice@example.org", "Alice", "/not-a-role-group", "/mqtt-lens"] do
        refute body =~ value, "the 403 page shows #{inspect(value)}"
      end
    end

    test "the 403 page has the standard response headers", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert conn.status == 403
      assert [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "default-src 'none'"
      assert csp =~ "frame-ancestors 'none'"
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]

      assert get_resp_header(conn, "strict-transport-security") == [
               "max-age=63072000; includeSubDomains"
             ]
    end
  end

  # -- criterion 8: with roles ------------------------------------------------

  describe "GET /auth/callback: with roles (criterion 8)" do
    test "redirects to /", %{fp: fp} do
      {_login, conn} = full_login(fp)
      assert location(conn) == "/"
    end

    test "Auth.Sessions gets sub, email, name, roles, scope and the id_token", %{fp: fp} do
      {_login, conn} = full_login(fp)
      {_token, session} = assert_logged_in(conn)

      assert [%{"id_token" => id_token}] = FakeProvider.issued_tokens(fp)
      assert session.sub == "user-1"
      assert session.email == "alice@example.org"
      assert session.name == "Alice"
      assert session.roles == ["viewer"]
      assert session.id_token == id_token
    end

    test "the scope is MqttLens.Authz.compile/2 of the roles and groups", %{fp: fp} do
      {_login, conn} = full_login(fp)
      {_token, session} = assert_logged_in(conn)

      expected = Authz.compile(roles(), [@dev_group])

      assert %Authz.Scope{} = session.scope
      assert session.scope.roles == expected.roles
      assert session.scope.allow == expected.allow
      assert session.scope.deny == expected.deny
      assert Authz.visible?(session.scope, "plant/line-1/temp")
      refute Authz.visible?(session.scope, "plant/secret/key")
      refute Authz.visible?(session.scope, "ops/x")
    end

    test "groups of two roles give both roles", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", [@ops_group, @dev_group]))

      {_login, conn} = full_login(fp)
      {_token, session} = assert_logged_in(conn)

      assert Enum.sort(session.roles) == ["ops", "viewer"]
      assert Authz.visible?(session.scope, "ops/x")
      assert Authz.visible?(session.scope, "plant/x")
    end

    test "logs login_success with sub, email and roles", %{fp: fp} do
      {_login, conn} = full_login(fp)
      assert_logged_in(conn)

      events = probe_events()
      assert [event | _] = assert_event(events, :login_success)
      dump = event_dump(event)
      assert dump =~ "user-1"
      assert dump =~ "alice@example.org"
      assert dump =~ "viewer"
      refute_event(events, :login_failed)
      refute_event(events, :login_denied)
    end

    test "renews the Phoenix session (no value of the old session stays)", %{fp: fp} do
      login = start_login()

      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{"planted" => "attacker-value"})
        |> then(&callback(login, fp, conn: &1))

      assert_logged_in(conn)
      assert get_session(conn, "planted") == nil
    end

    test "the new session opens / (the TopicsLive page)", %{fp: fp} do
      {_login, conn} = full_login(fp)
      {token, _session} = assert_logged_in(conn)

      page = token |> logged_in_conn() |> get("/")
      assert html_response(page, 200) =~ "Alice"
    end

    @tag sessions: [max_sessions: 0]
    test "Auth.Sessions full gives 503 and no session token", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert conn.status == 503
      assert get_resp_header(conn, "location") == []
      assert_no_session(conn)
    end
  end

  # -- criterion 9: no access or refresh token, nothing secret in the log -----

  describe "no access or refresh token is kept (criterion 9)" do
    test "the session and the Auth.Sessions tables hold no access or refresh token", %{fp: fp} do
      {_login, conn} = full_login(fp)
      {_token, session} = assert_logged_in(conn)

      assert [tokens] = FakeProvider.issued_tokens(fp)

      fields = session |> Map.from_struct() |> Map.keys()
      refute :access_token in fields
      refute :refresh_token in fields

      dump = session_tables_dump()
      assert :binary.match(dump, tokens["id_token"]) != :nomatch
      assert :binary.match(dump, tokens["access_token"]) == :nomatch
      assert :binary.match(dump, tokens["refresh_token"]) == :nomatch
    end

    test "the response holds no token of the provider", %{fp: fp} do
      {_login, conn} = full_login(fp)
      assert_logged_in(conn)

      assert [tokens] = FakeProvider.issued_tokens(fp)

      text =
        inspect(conn.resp_headers, limit: :infinity, printable_limit: :infinity) <>
          inspect(conn.resp_cookies, limit: :infinity, printable_limit: :infinity) <>
          (conn.resp_body || "")

      for key <- ["access_token", "refresh_token", "id_token"] do
        refute String.contains?(text, tokens[key]), "#{key} is in the response"
      end
    end
  end

  # All values of one login that must not be in a log line.
  defp secrets_of(fp, login, conn) do
    tokens = FakeProvider.issued_tokens(fp)
    requests = FakeProvider.token_requests(fp)

    session_cookie =
      case conn.resp_cookies[@session_cookie] do
        %{value: value} -> value
        _ -> nil
      end

    [
      login.cookie,
      login.params["state"],
      login.params["nonce"],
      login.params["code_challenge"],
      fp.client_secret,
      session_cookie,
      session_token(conn)
    ] ++
      Enum.flat_map(requests, &[&1.params["code"], &1.params["code_verifier"]]) ++
      Enum.flat_map(tokens, &[&1["access_token"], &1["refresh_token"], &1["id_token"]])
  end

  # Runs one login at the Logger level :info (the prod level) and checks the
  # captured log text and the log events.
  defp check_logs(fp, opts) do
    ref = make_ref()

    captured =
      capture_log([level: :debug], fn ->
        login = start_login()
        send(self(), {ref, login, callback(login, fp, opts)})
      end)

    assert_received {^ref, login, conn}

    secrets = secrets_of(fp, login, conn)
    assert Enum.any?(secrets, &is_binary/1)

    probe = Enum.map_join(probe_events(), "\n", &event_dump/1)

    refute_in(captured, secrets)
    refute_in(probe, secrets)
    conn
  end

  describe "no secret value in a log line (criterion 9)" do
    test "a successful login", %{fp: fp} do
      conn = check_logs(fp, [])
      assert location(conn) == "/"
    end

    test "a wrong state", %{fp: fp} do
      conn = check_logs(fp, state: "wrong-state-value-for-the-log-test")
      assert conn.status == 400
    end

    test "a refused ID token", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "nonce", "not-the-flow-nonce"))
      conn = check_logs(fp, [])
      assert conn.status >= 400
    end

    test "a login with no role", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", ["/not-a-role-group"]))
      conn = check_logs(fp, [])
      assert conn.status == 403
    end
  end

  # -- criterion 10: groups_source = "userinfo" fails closed ------------------

  describe "groups_source = \"userinfo\" (criterion 10)" do
    @tag oidc: %{"groups_source" => "userinfo"}
    test "gives the 403 page, login_failed and no session", %{fp: fp} do
      {_login, conn} = full_login(fp)

      assert html_response(conn, 403)
      assert_no_session(conn)

      events = probe_events()
      assert_event(events, :login_failed)
      refute_event(events, :login_success)
    end
  end
end

defmodule MqttLensWeb.AuthControllerTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
