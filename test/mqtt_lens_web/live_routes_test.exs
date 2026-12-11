defmodule MqttLensWeb.LiveRoutesTest do
  @moduledoc """
  The live routes and the LiveView socket lifetime (ml-afc.6, criteria 5, 6,
  7 and 8).

  Specs: features/routes.md (route table, live_session rule, "Login page"),
  features/sessions.md ("Socket lifetime (T12)"), features/web-security.md
  ("Cross-site protection (T9)": the session comes only from connect_info),
  architecture/testing.md (Auth row).

  Contract under test:

    * Every live route of `MqttLensWeb.Router` is in `live_session
      :authenticated` with `on_mount` `{MqttLensWeb.Auth, :require_session}`.
    * "/" is `MqttLensWeb.TopicsLive`.
    * Without a valid session, "/" and the socket connect redirect to
      "/login" and mount no LiveView. The connected mount reads the session
      only from connect_info, not from the session of the static render.
    * When the session expires or is gone, the LiveView redirects to
      "/login" at the next check. The interval comes from
      `config :mqtt_lens, MqttLensWeb.Auth, session_check_interval_ms: n`.
    * When `MqttLens.Auth.Sessions` deletes the session, the LiveView of
      that session stops.

  Not async: the tests replace the registered process
  `MqttLens.Auth.Sessions` with one that has an injected clock.
  """
  use MqttLensWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions

  @idle 30 * 60_000

  setup do
    %{clock: start_test_sessions()}
  end

  defp set_check_interval(ms) do
    original = Application.get_env(:mqtt_lens, MqttLensWeb.Auth)

    on_exit(fn ->
      if original,
        do: Application.put_env(:mqtt_lens, MqttLensWeb.Auth, original),
        else: Application.delete_env(:mqtt_lens, MqttLensWeb.Auth)
    end)

    Application.put_env(:mqtt_lens, MqttLensWeb.Auth, session_check_interval_ms: ms)
  end

  defp live_routes do
    for %{metadata: %{phoenix_live_view: live}} = route <- MqttLensWeb.Router.__routes__(),
        do: {route, live}
  end

  # A conn whose static render has the session of `token`, but whose socket
  # connect has the given connect_info session.
  defp with_connect_session(conn, session),
    do: Plug.Conn.put_private(conn, :live_view_connect_info, %{session: session})

  describe "live routes (criterion 5)" do
    test "the router has live routes" do
      assert live_routes() != []
    end

    test "every live route is in live_session :authenticated with require_session" do
      for {route, {module, _action, _opts, live_session}} <- live_routes() do
        assert live_session.name == :authenticated,
               "#{route.path} (#{inspect(module)}) is outside live_session :authenticated"

        hooks = Map.get(live_session.extra, :on_mount, [])

        assert Enum.any?(hooks, &match?(%{id: {MqttLensWeb.Auth, :require_session}}, &1)),
               "#{route.path} has no on_mount {MqttLensWeb.Auth, :require_session}"
      end
    end

    test "\"/\" is TopicsLive" do
      assert [{route, {MqttLensWeb.TopicsLive, _action, _opts, _ls}}] =
               Enum.filter(live_routes(), fn {route, _} -> route.path == "/" end)

      assert route.verb == :get
    end
  end

  describe "no valid session (criterion 6)" do
    test "GET / with no session redirects to /login", %{conn: conn} do
      conn = get(conn, "/")
      assert redirected_to(conn) == "/login"
    end

    test "live / with no session mounts no LiveView and redirects to /login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")
    end

    test "live / with an unknown token redirects to /login" do
      token = create_session!()
      unknown = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      session = Map.put(session_for(token), token_key(token), unknown)
      conn = Plug.Test.init_test_session(build_conn(), session)

      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")
    end

    test "socket connect with no session in connect_info redirects to /login" do
      token = create_session!()
      conn = token |> logged_in_conn() |> with_connect_session(%{})

      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")
    end

    test "socket connect with an unknown token in connect_info redirects to /login" do
      token = create_session!()
      unknown = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      connect_session = Map.put(session_for(token), token_key(token), unknown)
      conn = token |> logged_in_conn() |> with_connect_session(connect_session)

      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")
    end

    test "socket connect with a valid connect_info session mounts TopicsLive" do
      token = create_session!()
      conn = token |> logged_in_conn() |> with_connect_session(session_for(token))

      assert {:ok, _view, html} = live(conn, "/")
      assert html =~ "Signed in as Alice"
    end
  end

  describe "session check (criterion 7)" do
    test "an expired session redirects / to /login at the next check", %{clock: clock} do
      set_check_interval(20)
      token = create_session!()
      {:ok, view, _html} = live(logged_in_conn(token), "/")

      set_time(clock, t0() + @idle + 1)

      assert_redirect(view, "/login", 1_000)
    end

    test "a gone session redirects / to /login at the next check" do
      set_check_interval(20)
      token = create_session!()
      {:ok, view, _html} = live(logged_in_conn(token), "/")

      wipe_sessions_silently()

      assert_redirect(view, "/login", 1_000)
    end
  end

  describe "session deletion (criterion 8)" do
    test "Sessions.delete/1 closes the LiveView of that session" do
      token = create_session!()
      {:ok, view, _html} = live(logged_in_conn(token), "/")
      ref = Process.monitor(view.pid)

      :ok = Sessions.delete(token)

      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000
    end

    test "Sessions.delete/1 of another session does not close the LiveView" do
      token = create_session!()
      other = create_session!(%{sub: "user-2"})
      {:ok, view, _html} = live(logged_in_conn(token), "/")
      ref = Process.monitor(view.pid)

      :ok = Sessions.delete(other)

      refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 200
      assert render(view) =~ "Signed in as Alice"
    end
  end
end
