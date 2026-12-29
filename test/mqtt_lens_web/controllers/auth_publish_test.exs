defmodule MqttLensWeb.AuthPublishTest do
  @moduledoc """
  The login with the permission to send, the send window and `session_ref` (ml-orl.6).

  Spec: features/publish.md, rules P1.7, P2.2, P6.12, P7.1, P7.4, P7.5 and P7.8.

  Contract under test:

    * The controller reads the app env key `:publish` (the map of `MqttLens.Config.Publish`, or
      no value) at each login.
    * `GET /auth/login` has the parameter `max_age` (`send_window_minutes` times 60) only with
      sending on, `require_fresh_login = true` and the query parameter `send` with the exact
      value `1`. Nothing else in the login request changes.
    * `GET /auth/callback` compiles the permission from the groups that give the roles, and
      calculates the window from the checked ID token (`Oidc.send_window_ms/2`). This does not
      depend on the parameter `send` of the login. A closed window does not stop the login.
    * With sending off, the permission permits nothing and the window is closed, also when a
      role has a `publish` list.
    * The line of `login_success` ends with ` session_ref=<16 hexadecimal digits>`, also with
      sending off. No other event has it.

  Not async: the tests change app env keys, replace `Auth.Sessions`, start the worker under
  its default name, set the Logger level to `:info` and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir
  @moduletag :capture_log

  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @viewers "/mqtt-lens/dev"
  @senders "/mqtt-lens/senders"
  @topic "lab/test/a/set"
  @window_ms 15 * 60_000
  @usual_params ~w(client_id code_challenge code_challenge_method nonce redirect_uri
                   response_type scope state)
  @wait_ms 9_000
  @warm_up_ms 60_000

  @on %{
    enabled: true,
    anonymous: false,
    username: "sender",
    password: nil,
    client_id: "mqtt-lens-pub",
    allowed_topics: ["lab/test/+/set"],
    send_window_minutes: 15,
    require_fresh_login: false,
    max_payload_bytes: 4096,
    user_events_per_minute: 20,
    total_sends_per_minute: 30
  }
  @fresh %{@on | require_fresh_login: true}
  # Each value with sending off. The role in the app env has a `publish` list all the same.
  @off [
    :no_value,
    nil,
    %{@fresh | enabled: false},
    %{@on | enabled: false},
    %{@fresh | enabled: "true"},
    Map.delete(@fresh, :enabled),
    [enabled: true, send_window_minutes: 15, require_fresh_login: true]
  ]

  # -- setup ------------------------------------------------------------------

  # The first discovery loads many modules, and that is slow under load (ml-k5y).
  setup_all do
    fp = FakeProvider.start!()
    start_supervised!({Oidc, name: __MODULE__, issuer: fp.issuer, insecure_http_issuer: true})
    wait_ready(__MODULE__, @warm_up_ms)
  end

  # Tags:
  #   oidc: map - more [oidc] keys for MqttLens.Config.Oidc.load!/2
  setup ctx do
    keep_env([:oidc, :roles, :publish])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)

    fp = FakeProvider.start!()
    groups(fp, [@viewers, @senders])

    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    Application.put_env(:mqtt_lens, :roles, roles())
    clock = start_test_sessions()

    start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
    :ok = wait_ready(Oidc, @wait_ms)
    attach_log_probe()

    %{fp: fp, clock: clock}
  end

  defp keep_env(keys) do
    old = for key <- keys, do: {key, Application.fetch_env(:mqtt_lens, key)}
    on_exit(fn -> Enum.each(old, &restore_env/1) end)
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:mqtt_lens, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:mqtt_lens, key)

  defp publish(:no_value), do: Application.delete_env(:mqtt_lens, :publish)
  defp publish(value), do: Application.put_env(:mqtt_lens, :publish, value)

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

  defp roles do
    for {name, group, lists} <- [
          {"viewer", @viewers, %{"allow" => ["plant/#"], "deny" => []}},
          {"lab-tester", @senders,
           %{
             "allow" => ["lab/test/#"],
             "deny" => ["lab/test/locked/#"],
             "publish" => ["lab/test/+/set"]
           }}
        ] do
      {:ok, role} = Role.new(Map.merge(%{"name" => name, "groups" => [group]}, lists))
      role
    end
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

  defp groups(fp, groups, extra \\ %{}) do
    FakeProvider.put_id_token_claims(fp, &Map.merge(&1, Map.put(extra, "groups", groups)))
  end

  # The ID token has this auth_time. `:none`: no such claim.
  defp auth_time(fp, :none), do: groups(fp, [@viewers, @senders])

  defp auth_time(fp, value),
    do: groups(fp, [@viewers, @senders], %{"auth_time" => value})

  # -- browser helpers --------------------------------------------------------

  defp location(conn) do
    assert conn.status in [302, 303], "expected a redirect, got #{conn.status}"
    assert [location] = get_resp_header(conn, "location")
    location
  end

  # GET /auth/login. `query` is the text after the "?".
  defp start_login(query \\ "", conn \\ build_conn()) do
    conn = get(conn, "/auth/login" <> if(query == "", do: "", else: "?" <> query))
    uri = URI.parse(location(conn))
    %{conn: conn, pairs: Enum.to_list(URI.query_decoder(uri.query))}
  end

  defp max_ages(login), do: for({"max_age", value} <- login.pairs, do: value)

  # The full login. Returns the response of the callback.
  defp callback(fp, query \\ "", conn \\ build_conn()) do
    login = start_login(query, conn)
    params = Map.new(login.pairs)
    code = FakeProvider.authorize(fp, params)

    login.conn
    |> recycle()
    |> get("/auth/callback", %{"code" => code, "state" => params["state"]})
  end

  # A login that works. Returns the session token.
  defp log_in!(fp, query \\ "", conn \\ build_conn()) do
    conn = callback(fp, query, conn)
    assert location(conn) == "/"
    token = get_session(conn, token_key("probe-token-for-the-key-name"))
    assert {:ok, _session} = Sessions.lookup(token)
    token
  end

  defp access!(token) do
    assert {:ok, access} = Sessions.send_access(token)
    access
  end

  defp permits?(token, topic \\ @topic),
    do: PublishScope.permits?(access!(token).publish_scope, topic)

  defp window(token), do: access!(token).send_window

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_auth_publish_test_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  # The texts of the login events. The handler runs in the process of the request, which is
  # the test process, so all events are there.
  defp login_lines(acc \\ []) do
    receive do
      {:log_probe, %{msg: {:string, text}, meta: %{event: event}}} ->
        login_lines([{event, IO.chardata_to_string(text)} | acc])

      {:log_probe, _event} ->
        login_lines(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  # -- P7.8, point 1: the login request ----------------------------------------

  describe "GET /auth/login and max_age (P7.8)" do
    test "?send=1 with require_fresh_login has max_age = the send window in seconds" do
      for {minutes, seconds} <- [{15, "900"}, {1, "60"}, {60, "3600"}] do
        publish(%{@fresh | send_window_minutes: minutes})
        login = start_login("send=1")

        assert max_ages(login) == [seconds]

        assert login.pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
                 Enum.sort(["max_age" | @usual_params])
      end
    end

    test "each other login has the usual parameters only" do
      publish(@fresh)

      queries =
        ["", "send=", "send=0", "send=2", "send=11", "send=01", "send=true", "send=%201"] ++
          ["send[]=1", "send[1]=1", "SEND=1", "resend=1", "max_age=5", "send=0&max_age=5"]

      for query <- queries do
        login = start_login(query)
        assert max_ages(login) == [], "?#{query} gives max_age"
        assert login.pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort() == @usual_params, query
      end
    end

    test "a max_age of the user has no effect" do
      publish(@fresh)
      assert max_ages(start_login("send=1&max_age=999999")) == ["900"]
    end

    test "with require_fresh_login = false, ?send=1 has no max_age" do
      publish(@on)
      login = start_login("send=1")
      assert login.pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort() == @usual_params
    end

    test "with sending off, ?send=1 has no max_age" do
      for off <- @off do
        publish(off)
        login = start_login("send=1")
        assert login.pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort() == @usual_params, inspect(off)
      end
    end
  end

  # -- sending off --------------------------------------------------------------

  describe "a login with sending off (P2.2)" do
    test "gives a session that cannot send, also with a publish list and with ?send=1",
         %{fp: fp} do
      auth_time(fp, System.system_time(:second))

      for off <- @off, query <- ["", "send=1"] do
        publish(off)
        token = log_in!(fp, query)

        refute permits?(token), inspect(off)
        assert window(token) == :closed, inspect(off)
        assert access!(token).session_ref =~ ~r/\A[0-9a-f]{16}\z/
      end
    end
  end

  # -- P1.7 -----------------------------------------------------------------------

  describe "the permission of the login (P1.7)" do
    test "comes from the roles of the user", %{fp: fp} do
      publish(@on)
      token = log_in!(fp)

      assert permits?(token)
      refute permits?(token, "lab/test/locked/set")
      refute permits?(token, "lab/test/a/get")
      refute permits?(token, "plant/a/set")
      assert access!(token).sub == "user-1"
      assert Enum.sort(access!(token).roles) == ["lab-tester", "viewer"]
    end

    test "a user with no publish role logs in and cannot send", %{fp: fp} do
      publish(@on)
      groups(fp, [@viewers])
      refute permits?(log_in!(fp))
    end

    test "does not change the read scope", %{fp: fp} do
      publish(@on)
      assert {:ok, session} = fp |> log_in!() |> Sessions.lookup()
      expected = Authz.compile(roles(), [@viewers, @senders])

      assert {session.scope.roles, session.scope.allow, session.scope.deny} ==
               {expected.roles, expected.allow, expected.deny}

      assert Authz.visible?(session.scope, @topic)
      refute Authz.visible?(session.scope, "lab/test/locked/set")
    end

    test "a new login reads the groups again and ends the earlier session (T24)", %{fp: fp} do
      publish(@on)
      first = callback(fp)
      old = get_session(first, token_key("probe-token-for-the-key-name"))
      assert permits?(old)

      groups(fp, [@viewers])
      new = log_in!(fp, "", recycle(first))

      refute permits?(new)
      assert {:error, _} = Sessions.send_access(old)
      refute access!(new).session_ref == nil
    end

    @tag oidc: %{"groups_source" => "userinfo"}
    test "with userinfo, only the groups of the userinfo response count", %{fp: fp} do
      publish(@on)

      # The ID token has the group of the senders, the userinfo response does not.
      groups(fp, [@viewers, @senders])
      FakeProvider.put_userinfo(fp, claims: &Map.put(&1, "groups", [@viewers]))
      refute permits?(log_in!(fp))

      groups(fp, [@viewers])
      FakeProvider.put_userinfo(fp, claims: &Map.put(&1, "groups", [@senders]))
      assert permits?(log_in!(fp))
    end
  end

  # -- P7.1 and P7.8, points 2 and 3 ------------------------------------------------

  describe "the send window of the login (P7.1)" do
    test "is the configured time after the start of the session", %{fp: fp, clock: clock} do
      for minutes <- [15, 7] do
        publish(%{@on | send_window_minutes: minutes})
        assert window(log_in!(fp)) == {:open, minutes * 60_000}
      end

      publish(@on)
      token = log_in!(fp)
      set_time(clock, t0() + @window_ms - 1)
      assert window(token) == {:open, 1}
      set_time(clock, t0() + @window_ms)
      assert window(token) == :closed
    end

    test "with require_fresh_login = false, auth_time has no effect", %{fp: fp} do
      publish(@on)

      for value <- [:none, 0, System.system_time(:second) - 86_400, "x"],
          query <- ["", "send=1"] do
        auth_time(fp, value)
        assert window(log_in!(fp, query)) == {:open, @window_ms}
      end
    end
  end

  describe "the check of auth_time on the server (P7.8)" do
    setup do
      publish(@fresh)
    end

    test "an old auth_time makes the window shorter, with and without ?send=1",
         %{fp: fp, clock: clock} do
      for query <- ["", "send=1"] do
        set_time(clock, t0())
        before = System.system_time(:millisecond)
        login_at = div(before, 1_000) - 300
        auth_time(fp, login_at)
        token = log_in!(fp, query)
        later = System.system_time(:millisecond)

        ends_at = login_at * 1_000 + @window_ms
        assert {:open, left} = window(token)
        assert left in (ends_at - later)..(ends_at - before)

        # Activity does not make it longer.
        set_time(clock, t0() + left - 1)
        assert :ok = Sessions.touch(token)
        assert window(token) == {:open, 1}
        set_time(clock, t0() + left)
        assert window(token) == :closed
      end
    end

    test "auth_time a short time in the future does not make the window longer", %{fp: fp} do
      auth_time(fp, System.system_time(:second) + 30)
      assert window(log_in!(fp, "send=1")) == {:open, @window_ms}
    end

    test "a bad auth_time closes the window, and the login works", %{fp: fp} do
      now = System.system_time(:second)

      bad = [
        :none,
        nil,
        Integer.to_string(now),
        now + 0.5,
        [now],
        true,
        now - 900,
        now - 86_400,
        0,
        now + 3_600,
        now * 1_000
      ]

      for value <- bad, query <- ["", "send=1"] do
        auth_time(fp, value)
        token = log_in!(fp, query)

        assert window(token) == :closed, "auth_time #{inspect(value)}, ?#{query}"
        # The window is closed, not the permission and not the read access.
        assert permits?(token)
        assert {:ok, session} = Sessions.lookup(token)
        assert Authz.visible?(session.scope, "plant/a")
      end
    end

    @tag oidc: %{"groups_source" => "userinfo"}
    test "an auth_time of the userinfo response has no effect", %{fp: fp} do
      now = System.system_time(:second)
      auth_time(fp, :none)

      FakeProvider.put_userinfo(fp,
        claims: &Map.merge(&1, %{"groups" => [@senders], "auth_time" => now})
      )

      token = log_in!(fp, "send=1")
      assert permits?(token)
      assert window(token) == :closed
    end
  end

  # -- P7.4 and P7.5 ------------------------------------------------------------------

  describe "tokens and logout" do
    test "the session store has no access or refresh token with sending on (P7.4)", %{fp: fp} do
      publish(@fresh)
      auth_time(fp, System.system_time(:second))
      token = log_in!(fp, "send=1")
      assert {:open, _} = window(token)

      assert [tokens] = FakeProvider.issued_tokens(fp)
      state = :sys.get_state(Sessions)
      rows = :erlang.term_to_binary([:ets.tab2list(state.sessions), :ets.tab2list(state.by_sub)])

      assert :binary.match(rows, tokens["access_token"]) == :nomatch
      assert :binary.match(rows, tokens["refresh_token"]) == :nomatch
    end

    test "after a logout, the session cannot send (P7.5)", %{fp: fp} do
      publish(@on)
      token = log_in!(fp)
      assert {:open, _} = window(token)

      assert (token |> logged_in_conn() |> delete("/auth/logout")).status == 303
      assert {:error, _} = Sessions.send_access(token)
    end
  end

  # -- P6.12 ----------------------------------------------------------------------------

  describe "session_ref in the log (P6.12)" do
    test "login_success ends with the session_ref of the session", %{fp: fp} do
      for value <- [:no_value, @on] do
        publish(value)
        _ = login_lines()
        token = log_in!(fp)
        ref = access!(token).session_ref

        assert [{:login_success, line}] = login_lines()

        assert line ==
                 ~s(login_success sub="user-1" email="alice@example.org" ) <>
                   ~s(roles=["viewer", "lab-tester"] session_ref=#{ref})
      end
    end

    test "two logins have different values", %{fp: fp} do
      _ = log_in!(fp)
      _ = log_in!(fp)
      assert [{:login_success, a}, {:login_success, b}] = login_lines()
      refute a == b
    end

    test "a login with no role and a failed login have no session_ref", %{fp: fp} do
      groups(fp, ["/other"])
      assert callback(fp).status == 403
      groups(fp, [@viewers], %{"nonce" => "wrong"})
      assert callback(fp).status == 400

      assert [{:login_denied, denied}, {:login_failed, failed}] = login_lines()
      refute denied <> failed =~ "session_ref"
    end

    test "the response has no session_ref", %{fp: fp} do
      publish(@on)
      conn = callback(fp)
      ref = access!(get_session(conn, token_key("probe-token-for-the-key-name"))).session_ref

      refute inspect({conn.resp_headers, conn.resp_cookies, get_session(conn)},
               limit: :infinity,
               printable_limit: :infinity
             ) =~ ref

      refute conn.resp_body =~ ref
    end
  end
end

defmodule MqttLensWeb.AuthPublishTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
