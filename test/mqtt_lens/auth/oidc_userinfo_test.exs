defmodule MqttLens.Auth.OidcUserinfoTest do
  @moduledoc """
  `GET /auth/callback` with `groups_source = "userinfo"` (ml-afc.8).

  Specs: features/oidc-login.md ("Login flow" step 2 "Get the groups",
  "Provider requirements", "Group claim values", "Known limit: Entra ID group
  overage"), architecture/observability.md (login events, never-logged
  values).

  The tests use the HTTP routes only. They do not set a function name for the
  userinfo call. The setup is the same as in
  `MqttLensWeb.AuthControllerTest`: the config is in the app env keys `:oidc`
  and `:roles`, and the worker `MqttLens.Auth.Oidc` runs with its default
  name against `MqttLens.Auth.FakeProvider`.

  Before this task, each login with `groups_source = "userinfo"` gives the
  403 page. Because of this, a test for a failure also has one of these:

    * a check that the provider got exactly one userinfo request, or
    * a control: the same login passes when only the cause is removed.

  In a failure test the provider gives a good response from the second
  request on. An app that tries again or follows a redirect logs the user in,
  and the test fails.

  Not async: the tests change app env keys, replace `Auth.Sessions` and
  `Auth.Flows`, start the worker under its default name, set the Logger
  level, add a `:logger` handler and change the CA store of `:public_key`.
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

  @moduletag :tmp_dir
  @moduletag :capture_log
  @moduletag oidc: %{}

  @flow_cookie "__Host-mlens-flow"
  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @dev_group "/mqtt-lens/dev"
  @ops_group "/mqtt-lens/ops"

  # -- setup ------------------------------------------------------------------

  # Tags:
  #   oidc: map       - more [oidc] keys for MqttLens.Config.Oidc.load!/2
  #   discovery: map  - more keys of the discovery document
  setup ctx do
    keep_env([:oidc, :roles])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)
    attach_log_probe()

    fp = FakeProvider.start!()
    FakeProvider.put_discovery(fp, &Map.merge(&1, ctx[:discovery] || %{}))
    FakeProvider.put_userinfo(fp, [])

    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    Application.put_env(:mqtt_lens, :roles, roles())

    start_test_sessions()
    start_test_flows()
    start_worker(fp)

    # Drop the log events of the setup.
    _ = probe_events(0)

    %{fp: fp}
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

    table =
      Map.merge(
        %{
          "issuer" => fp.issuer,
          "insecure_http_issuer" => true,
          "client_id" => fp.client_id,
          "client_secret_file" => secret_file,
          "scopes" => ["openid", "groups"],
          "groups_source" => "userinfo"
        },
        ctx.oidc
      )

    OidcConfig.load!(%{"oidc" => table}, @endpoint_url)
  end

  defp roles do
    for {name, group, allow} <- [{"viewer", @dev_group, "plant/#"}, {"ops", @ops_group, "ops/#"}] do
      {:ok, role} =
        Role.new(%{"name" => name, "groups" => [group], "allow" => [allow], "deny" => []})

      role
    end
  end

  # Replaces the application child Auth.Flows. It comes back at the end.
  defp start_test_flows do
    case Supervisor.terminate_child(MqttLens.Supervisor, Flows) do
      :ok -> on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, Flows) end)
      {:error, :not_found} -> :ok
    end

    start_supervised!({Flows, []})
  end

  defp start_worker(fp) do
    start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
    assert wait_until(fn -> Oidc.ready?() end) == :ok
  end

  # The worker reads the discovery document one time. A new document needs a
  # new worker.
  defp restart_worker(fp, discovery_fun) do
    :ok = stop_supervised(Oidc)
    FakeProvider.put_discovery(fp, discovery_fun)
    start_worker(fp)
    _ = probe_events(0)
    :ok
  end

  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        :timeout

      true ->
        Process.sleep(10)
        wait_until(fun, deadline)
    end
  end

  # -- login helpers ----------------------------------------------------------

  # One full login: GET /auth/login, the provider page, GET /auth/callback.
  defp full_login(fp) do
    conn = get(build_conn(), "/auth/login")
    assert [location] = get_resp_header(conn, "location")
    params = URI.decode_query(URI.parse(location).query)
    code = FakeProvider.authorize(fp, params)

    build_conn()
    |> put_req_cookie(@flow_cookie, conn.resp_cookies[@flow_cookie].value)
    |> get("/auth/callback", %{"code" => code, "state" => params["state"]})
  end

  defp session_token(conn), do: get_session(conn, token_key("probe-token-for-the-key-name"))

  defp session_count,
    do: Sessions |> :sys.get_state() |> Map.fetch!(:sessions) |> :ets.info(:size)

  defp assert_logged_in(conn) do
    assert conn.status in [302, 303], "expected a login, got the status #{conn.status}"
    assert get_resp_header(conn, "location") == ["/"]
    assert token = session_token(conn), "no session token in the response"
    assert {:ok, session} = Sessions.lookup(token)
    session
  end

  # The 403 page and no session.
  defp assert_forbidden(conn) do
    assert html_response(conn, 403)
    assert get_resp_header(conn, "location") == []
    assert session_count() == 0, "a session was made in Auth.Sessions"
    assert session_token(conn) == nil, "the response has a session token"
  end

  # The 403 page, no session and the log event login_failed.
  defp assert_login_failed(conn) do
    assert_forbidden(conn)

    events = probe_events()
    assert named(events, :login_failed) != [], "no login_failed log event"
    assert named(events, :login_denied) == [], "unexpected login_denied log event"
    assert named(events, :login_success) == [], "unexpected login_success log event"
  end

  defp assert_one_userinfo_call(fp) do
    assert FakeProvider.hits(fp, :userinfo) == 1,
           "expected one userinfo request, got #{FakeProvider.hits(fp, :userinfo)}"
  end

  defp put_claims(fp, fun), do: FakeProvider.put_userinfo(fp, claims: fun)

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_oidc_userinfo_test_log_probe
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

  defp named(events, name), do: Enum.filter(events, &(Map.get(&1.meta, :event) == name))

  # -- criterion 1: the call --------------------------------------------------

  describe "the userinfo call (criterion 1)" do
    test "goes one time to userinfo_endpoint with the access token as bearer token", %{fp: fp} do
      conn = full_login(fp)
      assert_logged_in(conn)

      assert [%{"access_token" => access_token}] = FakeProvider.issued_tokens(fp)
      assert [request] = FakeProvider.userinfo_requests(fp)
      assert request.authorization == "Bearer " <> access_token
      assert request.query == "", "the userinfo request has a query"
    end

    test "each login makes its own call with its own access token", %{fp: fp} do
      for _ <- 1..2, do: fp |> full_login() |> assert_logged_in()

      sent = for request <- FakeProvider.userinfo_requests(fp), do: request.authorization

      issued =
        for tokens <- FakeProvider.issued_tokens(fp), do: "Bearer " <> tokens["access_token"]

      assert length(issued) == 2
      assert sent == issued
    end

    test "a userinfo endpoint that answers in 2 s is accepted", %{fp: fp} do
      FakeProvider.put_userinfo(fp, delay_ms: 2_000)

      fp |> full_login() |> assert_logged_in()
    end

    # A guard: it also passes before this task.
    @tag oidc: %{"groups_source" => "id_token"}
    test "groups_source = \"id_token\" makes no userinfo call", %{fp: fp} do
      fp |> full_login() |> assert_logged_in()

      assert FakeProvider.hits(fp, :userinfo) == 0
    end
  end

  describe "TLS checks of the userinfo call (criterion 1)" do
    setup %{fp: fp, tmp_dir: tmp_dir} do
      tls = FakeProvider.start_tls!(fp)
      ca_file = Path.join(tmp_dir, "ca.pem")
      File.write!(ca_file, tls.ca_pem)

      # The next :public_key.cacerts_get/0 loads the OS CA store again.
      on_exit(fn -> :public_key.cacerts_clear() end)

      %{ca_file: ca_file, tls_port: tls.port}
    end

    defp tls_endpoint(fp, host, port) do
      path = URI.parse(FakeProvider.default_discovery(fp.issuer)["userinfo_endpoint"]).path
      &Map.put(&1, "userinfo_endpoint", "https://#{host}:#{port}#{path}")
    end

    defp trust(ca_file), do: :ok = :public_key.cacerts_load(ca_file)

    test "a certificate from an unknown CA gives the 403 page", ctx do
      restart_worker(ctx.fp, tls_endpoint(ctx.fp, "localhost", ctx.tls_port))

      ctx.fp |> full_login() |> assert_login_failed()
      assert FakeProvider.userinfo_requests(ctx.fp) == [], "the app sent the access token"

      # Control: the same login passes when the CA is known.
      trust(ctx.ca_file)
      ctx.fp |> full_login() |> assert_logged_in()
      assert [%{scheme: :https}] = FakeProvider.userinfo_requests(ctx.fp)
    end

    test "a certificate for another host name gives the 403 page", ctx do
      trust(ctx.ca_file)
      restart_worker(ctx.fp, tls_endpoint(ctx.fp, "127.0.0.1", ctx.tls_port))

      ctx.fp |> full_login() |> assert_login_failed()
      assert FakeProvider.userinfo_requests(ctx.fp) == [], "the app sent the access token"

      # Control: the same login passes with the host name of the certificate.
      restart_worker(ctx.fp, tls_endpoint(ctx.fp, "localhost", ctx.tls_port))
      ctx.fp |> full_login() |> assert_logged_in()
      assert [%{scheme: :https}] = FakeProvider.userinfo_requests(ctx.fp)
    end
  end

  # -- criteria 2 to 4: failures ----------------------------------------------

  # {name, the first userinfo response}. Each response has the good claims
  # where the failure lets it, so only the named cause can stop the login.
  defp failure(:no_change), do: []
  defp failure(:sub_of_another_user), do: [claims: &Map.put(&1, "sub", "user-2")]
  defp failure(:sub_in_other_case), do: [claims: &Map.put(&1, "sub", "User-1")]
  defp failure(:sub_missing), do: [claims: &Map.delete(&1, "sub")]
  defp failure(:sub_null), do: [claims: &Map.put(&1, "sub", nil)]
  defp failure(:sub_in_a_list), do: [claims: &Map.put(&1, "sub", ["user-1"])]

  defp failure(:json_as_application_jwt), do: [content_type: "application/jwt"]
  defp failure(:signed_jwt), do: [content_type: "application/jwt", body: :jwt]
  defp failure(:text_plain), do: [content_type: "text/plain"]
  defp failure(:text_html), do: [content_type: "text/html; charset=utf-8"]
  defp failure(:other_json_type), do: [content_type: "application/problem+json"]
  defp failure(:json_prefix_type), do: [content_type: "application/jsonp"]
  defp failure(:no_content_type), do: [content_type: nil]

  defp failure(:status_201), do: [status: 201]
  defp failure(:status_401), do: [status: 401]
  defp failure(:status_403), do: [status: 403]
  defp failure(:status_500), do: [status: 500]
  defp failure(:status_503), do: [status: 503]

  defp failure(:status_401_with_dpop_nonce),
    do: [status: 401, headers: [{"dpop-nonce", "nonce-of-the-provider"}]]

  defp failure(:invalid_json), do: [body: ~s({"sub":"user-1","groups":["/mqtt-lens/dev"])]
  defp failure(:empty_body), do: [body: ""]

  defp failure(:json_list),
    do: [body: ~s([{"sub":"user-1","groups":["/mqtt-lens/dev"]}])]

  defp failure(:json_string), do: [body: ~s("user-1")]
  defp failure(:json_number), do: [body: "1"]
  defp failure(:json_null), do: [body: "null"]

  # The provider puts the access token in its error text.
  defp failure(:error_with_the_access_token),
    do: [status: 400, body: &Jason.encode!(%{"error" => "bad token " <> &1})]

  defp failure(:not_json_with_the_access_token), do: [body: &("bad token " <> &1)]

  @sub_failures [
    :sub_of_another_user,
    :sub_in_other_case,
    :sub_missing,
    :sub_null,
    :sub_in_a_list
  ]

  @type_failures [
    :json_as_application_jwt,
    :signed_jwt,
    :text_plain,
    :text_html,
    :other_json_type,
    :json_prefix_type,
    :no_content_type
  ]

  @call_failures [
    :status_201,
    :status_401,
    :status_401_with_dpop_nonce,
    :status_403,
    :status_500,
    :status_503,
    :invalid_json,
    :empty_body,
    :json_list,
    :json_string,
    :json_number,
    :json_null
  ]

  @token_echoes [:error_with_the_access_token, :not_json_with_the_access_token]

  # The first userinfo response is the failure, all later ones are good.
  defp put_failure(fp, name), do: FakeProvider.put_userinfo(fp, [failure(name), []])

  defp check_failure(fp, name) do
    put_failure(fp, name)

    conn = full_login(fp)

    assert_login_failed(conn)
    assert_one_userinfo_call(fp)
  end

  describe "a userinfo sub that is not the ID token sub gives the 403 page (criterion 2)" do
    for name <- @sub_failures do
      test("#{name}", %{fp: fp}, do: check_failure(fp, unquote(name)))
    end

    test "the ID token sub is the reference, not a fixed value", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "sub", "user-2"))
      check_failure(fp, :no_change)
    end

    test "an equal sub is accepted, and the session has it", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "sub", "user-2"))
      put_claims(fp, &Map.put(&1, "sub", "user-2"))

      assert (fp |> full_login() |> assert_logged_in()).sub == "user-2"
    end
  end

  describe "a Content-Type other than application/json gives the 403 page (criterion 3)" do
    # The discovery document lists signed userinfo, so oidcc can check the JWT.
    @describetag discovery: %{"userinfo_signing_alg_values_supported" => ["RS256"]}

    for name <- @type_failures do
      test("#{name}", %{fp: fp}, do: check_failure(fp, unquote(name)))
    end

    for type <- ["application/json; charset=utf-8", "application/json;charset=UTF-8"] do
      test "#{type} is accepted", %{fp: fp} do
        FakeProvider.put_userinfo(fp, content_type: unquote(type))

        fp |> full_login() |> assert_logged_in()
      end
    end
  end

  describe "a failed userinfo call gives the 403 page (criterion 4)" do
    for name <- @call_failures do
      test("#{name}", %{fp: fp}, do: check_failure(fp, unquote(name)))
    end

    test "status_302: the app does not follow the redirect", %{fp: fp} do
      target = FakeProvider.default_discovery(fp.issuer)["userinfo_endpoint"]
      FakeProvider.put_userinfo(fp, [[status: 302, headers: [{"location", target}]], []])

      fp |> full_login() |> assert_login_failed()
      assert_one_userinfo_call(fp)
    end

    @tag timeout: 60_000
    test "timeout: the app waits 10 s for the answer", %{fp: fp} do
      FakeProvider.put_userinfo(fp, [[delay_ms: 14_000], []])

      t0 = System.monotonic_time(:millisecond)
      conn = full_login(fp)
      elapsed = System.monotonic_time(:millisecond) - t0

      assert_login_failed(conn)
      assert_one_userinfo_call(fp)
      assert elapsed >= 9_000, "the request stopped after #{elapsed} ms, before 10 s"
      assert elapsed < 13_500, "the request stopped after #{elapsed} ms, not near 10 s"
    end

    # Each request gets no answer. There is no check for exactly one request:
    # httpc itself sends a request again when a kept connection closes.
    test "connection error: the provider closes the connection", %{fp: fp} do
      FakeProvider.put_userinfo(fp, close: true)

      fp |> full_login() |> assert_login_failed()
      assert FakeProvider.hits(fp, :userinfo) >= 1
    end

    test "connection error: no server at the userinfo_endpoint", %{fp: fp} do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)

      restart_worker(
        fp,
        &Map.put(&1, "userinfo_endpoint", "http://127.0.0.1:#{port}/userinfo")
      )

      fp |> full_login() |> assert_login_failed()

      # Control: the same login passes with the endpoint of the provider.
      restart_worker(fp, & &1)
      fp |> full_login() |> assert_logged_in()
    end

    test "the 403 page is generic: no user data and no group values", %{fp: fp} do
      put_failure(fp, :sub_of_another_user)

      body = fp |> full_login() |> html_response(403)

      assert_one_userinfo_call(fp)

      for value <- ["user-1", "user-2", "alice@example.org", "Alice", @dev_group] do
        refute body =~ value, "the 403 page shows #{inspect(value)}"
      end
    end
  end

  # -- criterion 5: no userinfo_endpoint --------------------------------------

  describe "no userinfo_endpoint in discovery (criterion 5)" do
    test "gives the 403 page, no session and login_failed", %{fp: fp} do
      restart_worker(fp, &Map.delete(&1, "userinfo_endpoint"))

      fp |> full_login() |> assert_login_failed()
      assert FakeProvider.hits(fp, :userinfo) == 0

      # Control: the same login passes with the userinfo_endpoint.
      restart_worker(fp, & &1)
      fp |> full_login() |> assert_logged_in()
    end
  end

  # -- criterion 6: the groups ------------------------------------------------

  defp bad_groups(:number), do: 42
  defp bad_groups(:map), do: %{"g" => @dev_group}
  defp bad_groups(:null), do: nil
  defp bad_groups(:list_with_a_number), do: [@dev_group, 1]
  defp bad_groups(:list_with_a_null), do: [@dev_group, nil]
  defp bad_groups(:other_case), do: [String.upcase(@dev_group)]

  describe "the groups come from the userinfo response (criterion 6)" do
    test "a list of strings gives groups", %{fp: fp} do
      put_claims(fp, &Map.put(&1, "groups", [@dev_group, @ops_group, "/x"]))

      session = fp |> full_login() |> assert_logged_in()

      assert Enum.sort(session.roles) == ["ops", "viewer"]
      assert Authz.visible?(session.scope, "plant/x")
      assert Authz.visible?(session.scope, "ops/x")
    end

    test "one string gives groups", %{fp: fp} do
      put_claims(fp, &Map.put(&1, "groups", @ops_group))

      assert (fp |> full_login() |> assert_logged_in()).roles == ["ops"]
    end

    for name <- [:number, :map, :null, :list_with_a_number, :list_with_a_null, :other_case] do
      test "#{name} gives no role (403, no session)", %{fp: fp} do
        put_claims(fp, &Map.put(&1, "groups", bad_groups(unquote(name))))

        fp |> full_login() |> assert_forbidden()
        assert_one_userinfo_call(fp)
      end
    end

    test "a missing claim gives the 403 page, also when the ID token has groups", %{fp: fp} do
      put_claims(fp, &Map.delete(&1, "groups"))

      fp |> full_login() |> assert_forbidden()
      assert_one_userinfo_call(fp)
      assert [%{"id_token" => id_token}] = FakeProvider.issued_tokens(fp)
      assert JOSE.JWT.peek_payload(id_token).fields["groups"] == [@dev_group]
    end

    test "the ID token needs no groups claim", %{fp: fp} do
      FakeProvider.put_id_token_claims(fp, &Map.delete(&1, "groups"))

      assert (fp |> full_login() |> assert_logged_in()).roles == ["viewer"]
    end

    test "the groups of the ID token are not added", %{fp: fp} do
      put_claims(fp, &Map.put(&1, "groups", [@ops_group]))

      session = fp |> full_login() |> assert_logged_in()

      assert session.roles == ["ops"]
      refute Authz.visible?(session.scope, "plant/x")
    end

    @tag oidc: %{"groups_claim" => "https://example.org/groups"}
    test "the configured groups_claim is used", %{fp: fp} do
      put_claims(fp, &Map.put(&1, "https://example.org/groups", [@ops_group]))

      assert (fp |> full_login() |> assert_logged_in()).roles == ["ops"]
    end

    @tag oidc: %{"groups_claim" => "https://example.org/groups"}
    test "the default claim is not used when another groups_claim is configured", %{fp: fp} do
      fp |> full_login() |> assert_forbidden()
      assert_one_userinfo_call(fp)
    end

    test "a good response with no role logs login_denied with sub and groups", %{fp: fp} do
      put_claims(fp, &Map.put(&1, "groups", ["/not-a-role-group"]))

      fp |> full_login() |> assert_forbidden()
      assert_one_userinfo_call(fp)

      events = probe_events()
      assert [event] = named(events, :login_denied)
      assert inspect(event.msg, limit: :infinity) =~ "user-1"
      assert inspect(event.msg, limit: :infinity) =~ "/not-a-role-group"
      assert named(events, :login_success) == []
    end

    test "the app does not follow a claim reference (_claim_sources)", %{fp: fp} do
      jwks_hits = FakeProvider.hits(fp, :jwks)

      # The jwks path is only a path where the provider counts the requests.
      source = %{"endpoint" => fp.issuer <> "/jwks", "access_token" => "source-token"}

      put_claims(fp, fn claims ->
        claims
        |> Map.delete("groups")
        |> Map.merge(%{
          "_claim_names" => %{"groups" => "src1"},
          "_claim_sources" => %{"src1" => source}
        })
      end)

      fp |> full_login() |> assert_forbidden()
      assert_one_userinfo_call(fp)
      assert FakeProvider.hits(fp, :jwks) == jwks_hits, "the app followed the claim reference"
    end
  end

  # -- criterion 7: the access token ------------------------------------------

  describe "the access token is not kept after the call (criterion 7)" do
    test "it is not in the session, the response or the provider worker", %{fp: fp} do
      conn = full_login(fp)
      session = assert_logged_in(conn)
      assert_one_userinfo_call(fp)

      assert [tokens] = FakeProvider.issued_tokens(fp)
      assert session.id_token == tokens["id_token"]

      state = :sys.get_state(Sessions)

      places = %{
        session: session,
        session_tables: Enum.map([state.sessions, state.by_sub], &:ets.tab2list/1),
        session_cookie: get_session(conn),
        conn: {conn.assigns, conn.private, conn.resp_headers, conn.resp_cookies, conn.resp_body},
        worker: {:sys.get_state(Oidc), :ets.tab2list(Oidc)},
        flows: :sys.get_state(Flows)
      }

      for {place, term} <- places, key <- ["access_token", "refresh_token"] do
        assert :binary.match(:erlang.term_to_binary(term), tokens[key]) == :nomatch,
               "the #{key} is in: #{place}"
      end
    end
  end

  # Runs one login at the Logger level :debug and checks the captured text and
  # the log events (message and metadata).
  defp check_no_token_in_log(fp) do
    Logger.configure(level: :debug)
    captured = capture_log([level: :debug], fn -> full_login(fp) end)

    dump =
      Enum.map_join(probe_events(), "\n", fn event ->
        inspect({event.msg, event.meta}, limit: :infinity, printable_limit: :infinity)
      end)

    assert dump =~ "login_", "no login event in the log"
    assert_one_userinfo_call(fp)
    assert [tokens] = FakeProvider.issued_tokens(fp)

    for text <- [captured, dump], {key, token} <- tokens do
      refute String.contains?(text, token), "the #{key} is in the log"
    end
  end

  describe "the access token is in no log line (criterion 7)" do
    test("a successful login", %{fp: fp}, do: check_no_token_in_log(fp))

    for name <- @sub_failures ++ @type_failures ++ @call_failures ++ @token_echoes do
      test "#{name}", %{fp: fp} do
        put_failure(fp, unquote(name))
        check_no_token_in_log(fp)
      end
    end
  end
end

defmodule MqttLens.Auth.OidcUserinfoTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
