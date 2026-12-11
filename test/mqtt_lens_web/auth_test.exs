defmodule MqttLensWeb.AuthTest.ProbeLive do
  @moduledoc false
  # A LiveView with the same on_mount as the live_session :authenticated. It
  # has one user event and one server message, so the tests can see which of
  # them call Sessions.touch/1.
  use Phoenix.LiveView

  on_mount {MqttLensWeb.Auth, :require_session}

  @impl true
  def render(assigns), do: ~H"<p>probe</p>"

  @impl true
  def handle_event("ping", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(:server_push, socket), do: {:noreply, socket}
end

defmodule MqttLensWeb.AuthTest do
  @moduledoc """
  Tests of `MqttLensWeb.Auth` (ml-afc.6, criteria 3, 4 and 7).

  Specs: features/sessions.md ("Sessions", "Socket lifetime (T12)"),
  features/routes.md (live_session rule, "/" without a session redirects to
  "/login", owner decision D5).

  Contract under test:

    * `log_in(conn, token)` renews the Phoenix session (session fixation) and
      puts the token and `live_socket_id` = "sessions:<hex SHA-256(token)>".
    * `log_out(conn)` removes the token from the Phoenix session.
    * `on_mount({MqttLensWeb.Auth, :require_session}, ...)` looks up the
      token in `MqttLens.Auth.Sessions`. A missing, unknown or expired token
      redirects to "/login". A valid token assigns `current_user` (sub,
      email, name, roles) and `scope`, and never the id_token.
    * User events (handle_event) call `Sessions.touch/1`. Server messages and
      the periodic check do not.
    * The LiveView checks its session every 60 s. The interval comes from
      `config :mqtt_lens, MqttLensWeb.Auth, session_check_interval_ms: n`, so
      the tests use a small value. When the session is gone or expired, the
      LiveView redirects to "/login".

  Not async: the tests replace the registered process
  `MqttLens.Auth.Sessions` with one that has an injected clock.
  """
  use MqttLensWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLensWeb.Auth
  alias MqttLensWeb.AuthTest.ProbeLive

  @idle 30 * 60_000
  @id_token "eyJ.test-id-token-do-not-show.sig"

  setup do
    %{clock: start_test_sessions()}
  end

  defp set_check_interval(ms) do
    original = Application.get_env(:mqtt_lens, Auth)

    on_exit(fn ->
      if original,
        do: Application.put_env(:mqtt_lens, Auth, original),
        else: Application.delete_env(:mqtt_lens, Auth)
    end)

    Application.put_env(:mqtt_lens, Auth, session_check_interval_ms: ms)
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp last_active_at(token) do
    {:ok, session} = Sessions.lookup(token)
    session.last_active_at
  end

  describe "log_in/2 and log_out/1" do
    test "log_in renews the session and puts only the token and live_socket_id" do
      token = create_session!()

      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{"old" => "fixation"})
        |> Auth.log_in(token)

      assert conn.private[:plug_session_info] == :renew
      session = get_session(conn)

      refute Map.has_key?(session, "old")
      assert session["live_socket_id"] == socket_id(token)
      assert [key] = Map.keys(session) -- ["live_socket_id"]
      assert session[key] == token
    end

    test "log_out removes the token from the session" do
      token = create_session!()
      conn = token |> logged_in_conn() |> Auth.log_out()
      session = get_session(conn)

      refute token in Map.values(session)
      refute Map.has_key?(session, "live_socket_id")
      assert conn.private[:plug_session_info] in [:drop, :renew]
    end
  end

  describe "on_mount :require_session (criteria 3 and 4)" do
    test "no token redirects to /login" do
      conn = Plug.Test.init_test_session(build_conn(), %{})

      assert {:error, {:redirect, %{to: "/login"}}} = live_isolated(conn, ProbeLive)
    end

    test "an unknown token redirects to /login" do
      token = create_session!()
      unknown = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      session = Map.put(session_for(token), token_key(token), unknown)
      conn = Plug.Test.init_test_session(build_conn(), session)

      assert {:error, {:redirect, %{to: "/login"}}} = live_isolated(conn, ProbeLive)
    end

    test "a token of a non-binary type redirects to /login" do
      token = create_session!()
      session = Map.put(session_for(token), token_key(token), 12_345)
      conn = Plug.Test.init_test_session(build_conn(), session)

      assert {:error, {:redirect, %{to: "/login"}}} = live_isolated(conn, ProbeLive)
    end

    test "an idle-expired token redirects to /login", %{clock: clock} do
      token = create_session!()
      set_time(clock, t0() + @idle + 1)

      assert {:error, {:redirect, %{to: "/login"}}} =
               live_isolated(logged_in_conn(token), ProbeLive)
    end

    test "a deleted token redirects to /login" do
      token = create_session!()
      :ok = Sessions.delete(token)

      assert {:error, {:redirect, %{to: "/login"}}} =
               live_isolated(logged_in_conn(token), ProbeLive)
    end

    test "a valid token assigns current_user and scope" do
      scope = %MqttLens.Authz.Scope{roles: ["viewer", "ops"]}
      token = create_session!(%{roles: ["viewer", "ops"], scope: scope})

      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)
      assigns = assigns(view)

      assert %{sub: "user-1", email: "alice@example.org", name: "Alice", roles: ["viewer", "ops"]} =
               assigns.current_user

      assert assigns.scope == scope
    end

    test "the assigns never hold the id_token" do
      token = create_session!()

      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)
      assigns = assigns(view)

      refute Map.has_key?(assigns, :id_token)
      refute is_map(assigns.current_user) and Map.has_key?(assigns.current_user, :id_token)
      assert :binary.match(:erlang.term_to_binary(assigns), @id_token) == :nomatch
    end
  end

  describe "touch and the periodic check (criterion 7)" do
    test "a user event calls Sessions.touch/1", %{clock: clock} do
      token = create_session!()
      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)
      assert last_active_at(token) == t0()

      set_time(clock, t0() + 1_000)
      render_hook(view, "ping", %{})

      assert last_active_at(token) == t0() + 1_000
    end

    test "a server message does not call Sessions.touch/1", %{clock: clock} do
      token = create_session!()
      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)

      set_time(clock, t0() + 1_000)
      send(view.pid, :server_push)
      _ = render(view)

      assert last_active_at(token) == t0()
    end

    test "the periodic check does not call Sessions.touch/1", %{clock: clock} do
      set_check_interval(10)
      token = create_session!()
      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)

      set_time(clock, t0() + 1_000)
      Process.sleep(100)
      _ = render(view)

      assert last_active_at(token) == t0()
    end

    test "an open tab with only server messages expires after the idle time", %{clock: clock} do
      set_check_interval(20)
      token = create_session!()
      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)

      send(view.pid, :server_push)
      set_time(clock, t0() + @idle + 1)

      assert_redirect(view, "/login", 1_000)
    end

    test "a gone session (no disconnect broadcast) redirects to /login at the next check" do
      set_check_interval(20)
      token = create_session!()
      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)

      wipe_sessions_silently()

      assert_redirect(view, "/login", 1_000)
    end

    test "with the default interval, no check happens in a short time", %{clock: clock} do
      token = create_session!()
      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)

      wipe_sessions_silently()
      set_time(clock, t0() + 1)
      Process.sleep(100)

      assert render(view) =~ "probe"
    end
  end
end
