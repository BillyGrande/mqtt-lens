defmodule MqttLensWeb.LiveLimitsUserTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end

defmodule MqttLensWeb.LiveLimitsUserTest do
  @moduledoc """
  The limit of the counted sockets of one user over all sessions, and the heap limit of a
  socket above a limit (ml-y05.35.2.5).

  Specs: features/web-security.md ("Request limits"), architecture/resource-safety.md
  ("Process limits"), architecture/threat-model.md (T6, T8).

  ## Contract

    * `config :mqtt_lens, MqttLensWeb.LiveLimits`, key `sockets_per_user`, read at run
      time. A user is the `sub` of the session.
    * With no key, the limit is 2 x `sockets_per_session` (the value in use at the mount), so
      8 with no config. A user can thus fill two sessions. An explicit `sockets_per_user`
      always wins, also when it is above or below this value.
    * A socket is counted only if it has a slot of its session, of its user and of the total.
      A socket that is not counted holds no slot, also while its LiveView runs. It gets the
      assign `limit_reached: true`, as for the limits of `live_limits_test.exs`.
    * `LiveLimits.socket_count/0` and `/1` count only sockets, not the slots of the users.
    * The limit is atomic. The LiveView process that stops frees its slot.
    * Each connected `TopicsLive` has the same `max_heap_size` flag, counted or not. The
      static render runs in the HTTP request process and sets no flag.

  ## How a test mounts many sockets at the same time

  The test client of LiveView can only mount from the test process, one after the other.
  `mount_at_once/1` thus calls `MqttLensWeb.Auth.on_mount/4` in many processes, with a
  connected socket that has no transport. The processes wait at a barrier before the call.

  The controls, which also pass without the limit of a user, have "(control)" in the name.

  Not async: the tests replace the registered process `MqttLens.Auth.Sessions`, change the
  application env and count the sockets of the whole node.
  """
  use MqttLensWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.LiveLimitsUserTest.LogProbe
  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket

  require Logger

  @moduletag :capture_log

  @limit_text "Too many open tabs. Close a tab and reload."
  @dispatcher_topic "mqtt_lens:messages"
  @timeout 5_000

  setup do
    original = Application.fetch_env(:mqtt_lens, LiveLimits)
    Application.delete_env(:mqtt_lens, LiveLimits)

    on_exit(fn ->
      case original do
        {:ok, old} -> Application.put_env(:mqtt_lens, LiveLimits, old)
        :error -> Application.delete_env(:mqtt_lens, LiveLimits)
      end

      # The next test starts with no counted socket.
      wait_until(fn -> LiveLimits.socket_count() == 0 end)
    end)

    # The test client is linked to the test, and it stops with its LiveView.
    Process.flag(:trap_exit, true)
    start_test_sessions()
    :ok
  end

  # --- criterion 1 and 5: the limit of a user -------------------------------------------

  describe "sockets of one user (criteria 1 and 5)" do
    test "the default is 8 over all sessions, and the ninth socket gets limit_reached" do
      [one, two, three] = sessions("user-a", 3)
      for token <- [one, two], _ <- 1..4, do: open_counted(token)
      assert LiveLimits.socket_count() == 8

      view = open_limited(three)

      topics = Registry.keys(MqttLens.PubSub, view.pid)
      refute @dispatcher_topic in topics
      assert LiveLimits.socket_count(socket_id(three)) == 0
      assert LiveLimits.socket_count() == 8
    end

    test "the default is also 8 when only other keys are set" do
      set_limits(events_per_second: 100, sockets_total: 100)
      [one, two, three] = sessions("user-a", 3)
      for token <- [one, two], _ <- 1..4, do: open_counted(token)

      open_limited(three)
    end

    test "with no key the limit is two times the sockets_per_session in use" do
      set_limits(sockets_per_session: 1)
      [one, two, three] = sessions("user-a", 3)
      open_counted(one)
      open_counted(two)
      open_limited(three)

      # The page reads the value at its mount: now the limit is 6.
      set_limits(sockets_per_session: 3)
      for token <- [one, one, two, two], do: open_counted(token)
      assert LiveLimits.socket_count() == 6
      open_limited(three)
    end

    test "with no key a high sockets_per_session also raises the limit of a user (control)" do
      # As the setup of the page tests, which open many pages of one user.
      set_limits(sockets_per_session: 1_000, sockets_total: 1_000)
      for token <- sessions("user-a", 5), _ <- 1..4, do: open_counted(token)
      assert LiveLimits.socket_count() == 20
    end

    test "an explicit sockets_per_user wins, above and below two times the session limit" do
      set_limits(sockets_per_session: 1, sockets_per_user: 3)
      [one, two, three, four] = sessions("user-a", 4)
      for token <- [one, two, three], do: open_counted(token)
      open_limited(four)

      set_limits(sockets_per_session: 1_000, sockets_per_user: 4)
      open_counted(four)
      open_limited(four)
    end

    test "the option sockets_per_user is read at each mount" do
      [one, two] = sessions("user-a", 2)
      set_limits(sockets_per_user: 1)
      open_counted(one)
      open_limited(two)

      set_limits(sockets_per_user: 2)
      open_counted(two)
      open_limited(two)
    end

    test "the limit of a session and of the total stay the same (control)" do
      set_limits(sockets_per_user: 100)
      [one, two] = sessions("user-a", 2)
      for _ <- 1..4, do: open_counted(one)
      open_limited(one)

      set_limits(sockets_per_user: 100, sockets_total: 5)
      open_counted(two)
      open_limited(two)
      assert LiveLimits.socket_count(socket_id(one)) == 4
      assert LiveLimits.socket_count(socket_id(two)) == 1
      assert LiveLimits.socket_count() == 5
    end
  end

  # --- criterion 2: atomic, and no slot stays --------------------------------------------

  describe "sockets that mount at the same time (criterion 2)" do
    test "one user never gets more than the limit" do
      set_limits(sockets_per_session: 1_000, sockets_per_user: 8, sockets_total: 1_000)

      for round <- 1..25 do
        tokens = sessions("user-race-#{round}", 5)
        mounted = mount_at_once(for token <- tokens, _ <- 1..8, do: token)

        # No other limit applies here, so the user also gets all of the 8 slots.
        assert Enum.count(mounted, & &1.counted?) == 8, "round #{round}"
        assert LiveLimits.socket_count() == 8

        stop_mounted(mounted)
        wait_until(fn -> LiveLimits.socket_count() == 0 end)
      end
    end

    test "with all three limits, no limit is exceeded and a refused socket holds no slot" do
      set_limits(sockets_per_session: 2, sockets_per_user: 4, sockets_total: 9)

      for round <- 1..10 do
        users = for n <- 1..3, do: sessions("user-mix-#{round}-#{n}", 3)
        mounted = mount_at_once(for tokens <- users, token <- tokens, _ <- 1..6, do: token)
        {counted, refused} = Enum.split_with(mounted, & &1.counted?)

        assert LiveLimits.socket_count() == length(counted)
        assert length(counted) <= 9

        for tokens <- users do
          assert Enum.count(counted, &(&1.token in tokens)) <= 4

          for token <- tokens do
            n = Enum.count(counted, &(&1.token == token))
            assert n <= 2
            assert LiveLimits.socket_count(socket_id(token)) == n
          end
        end

        # The refused sockets stay, so a slot that one of them holds is missing here.
        stop_mounted(counted)
        wait_until(fn -> LiveLimits.socket_count() == 0 end)
        [[a1, a2, a3], [b1, b2, b3], [c1, c2, _c3]] = users

        again =
          for token <- [a1, a1, a2, a2, a3, b1, b1, b2, b2, b3, c1, c2],
              do: hd(mount_at_once([token]))

        # The limit of the user refuses a3 and b3, the limit of the total refuses c2.
        assert Enum.map(again, & &1.counted?) ==
                 [true, true, true, true, false, true, true, true, true, false, true, false]

        stop_mounted(refused ++ again)
        wait_until(fn -> LiveLimits.socket_count() == 0 end)
      end
    end
  end

  describe "the slot of a user (criterion 2)" do
    for reason <- [:kill, :shutdown] do
      test "a LiveView that stops with #{reason} frees its slot" do
        set_limits(sockets_per_user: 2)
        [one, two, three] = sessions("user-a", 3)
        view = open_counted(one)
        open_counted(two)
        open_limited(three)

        close(view, unquote(reason))
        open_counted(three)
        open_limited(one)
      end
    end

    test "a socket above the limit of its session holds no slot of the user" do
      set_limits(sockets_per_session: 1, sockets_per_user: 2)
      [one, two, three] = sessions("user-a", 3)
      open_counted(one)
      for _ <- 1..3, do: open_limited(one)

      open_counted(two)
      open_limited(three)
    end

    test "a socket above the total limit holds no slot of its user and of its session" do
      set_limits(sockets_per_session: 1, sockets_per_user: 1, sockets_total: 1)
      [first] = sessions("user-a", 1)
      [one, two] = sessions("user-b", 2)
      view = open_counted(first)
      for _ <- 1..3, do: open_limited(one)
      assert LiveLimits.socket_count(socket_id(one)) == 0

      close(view, :kill)
      open_counted(one)

      # Only the limit of the user refuses this one.
      set_limits(sockets_per_session: 1, sockets_per_user: 1)
      open_limited(two)
    end

    test "a socket above the limit of its user holds no slot of its session and of the total" do
      set_limits(sockets_per_session: 1, sockets_per_user: 1, sockets_total: 2)
      [one, two] = sessions("user-a", 2)
      [other] = sessions("user-b", 1)
      view = open_counted(one)
      for _ <- 1..3, do: open_limited(two)
      assert LiveLimits.socket_count(socket_id(two)) == 0
      assert LiveLimits.socket_count() == 1

      open_counted(other)
      close(view, :kill)
      open_counted(two)
    end
  end

  # --- criterion 3: two users ------------------------------------------------------------

  describe "two users (criterion 3)" do
    test "a user at the limit does not limit an other user, also with the same name and email" do
      set_limits(sockets_per_user: 2)
      [one, two, three] = sessions("user-a", 3)
      open_counted(one)
      open_counted(two)
      open_limited(three)

      # create_session!/1 gives the same name, email and roles to all of them.
      for sub <- ["user-b", "USER-A", "user-a ", "user-a1", "user"] do
        [token] = sessions(sub, 1)
        open_counted(token)
        open_counted(token)
        open_limited(token)
      end
    end

    test "the sub is the user: a different name and email give no new slots" do
      set_limits(sockets_per_user: 1)
      one = create_session!(%{sub: "user-a", name: "Alice", email: "alice@example.org"})
      two = create_session!(%{sub: "user-a", name: "Bob", email: "bob@example.org"})

      open_counted(one)
      open_limited(two)
    end

    test "a refused socket writes no log line with the sub, and the metrics do not have it" do
      sub = "sub-7c1e-not-in-a-log"
      set_limits(sockets_per_user: 1)
      [one, two] = sessions(sub, 2)
      attach_log_probe()

      open_counted(one)
      open_limited(two)
      metrics = metrics()

      # The marker shows that the probe gets the log events.
      Logger.warning("log-probe-marker")
      logs = log_texts()
      assert Enum.any?(logs, &(&1 =~ "log-probe-marker"))
      for text <- logs, do: refute(text =~ sub)

      refute metrics =~ sub
      assert metrics =~ ~r/^mqtt_lens_live_sockets 1$/m
    end
  end

  # --- criterion 4: the heap limit ----------------------------------------------------------

  describe "the heap limit of a socket above a limit (criterion 4)" do
    test "above the limit of the session it is the same as for a counted socket" do
      set_limits(sockets_per_session: 1)
      [token] = sessions("user-a", 1)

      assert_same_heap_limit(open_counted(token), open_limited(token))
    end

    test "above the limit of the user it is the same as for a counted socket" do
      set_limits(sockets_per_user: 1)
      [one, two] = sessions("user-a", 2)

      assert_same_heap_limit(open_counted(one), open_limited(two))
    end

    test "above the total limit it is the same as for a counted socket" do
      set_limits(sockets_total: 1)
      [one] = sessions("user-a", 1)
      [two] = sessions("user-b", 1)

      assert_same_heap_limit(open_counted(one), open_limited(two))
    end

    test "the static render sets no heap limit on the HTTP request process (control)" do
      [token] = sessions("user-a", 1)
      before = heap_limit(self())

      # The test client runs the request in the test process.
      assert token |> logged_in_conn() |> get("/") |> html_response(200) =~ "Signed in as"
      assert heap_limit(self()) == before
    end
  end

  # --- criterion 6: the text ------------------------------------------------------------------

  describe "the text of the page (criterion 6)" do
    test "it is true for the limit of a user: close a tab of an other session, then reload" do
      set_limits(sockets_per_user: 1)
      [one, two] = sessions("user-a", 2)
      view = open_counted(one)
      limited = open_limited(two)

      # No user data and no config value.
      text = limited |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
      for value <- ["user-a", "Alice", "alice@example.org"], do: refute(text =~ value)
      refute text =~ ~r/\d/

      close(view, :shutdown)
      close(limited, :shutdown)
      open_counted(two)
    end
  end

  # --- helpers: pages ----------------------------------------------------------------------------

  defp set_limits(opts), do: Application.put_env(:mqtt_lens, LiveLimits, opts)

  defp sessions(sub, n), do: for(_ <- 1..n//1, do: create_session!(%{sub: sub}))

  defp open(token) do
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    view
  end

  defp limit_reached?(view),
    do: Map.get(:sys.get_state(view.pid).socket.assigns, :limit_reached, false)

  defp open_counted(token) do
    view = open(token)
    refute limit_reached?(view), "the socket must be counted, but it has limit_reached: true"
    html = render(view)
    assert html =~ "Signed in as"
    refute html =~ @limit_text
    view
  end

  defp open_limited(token) do
    view = open(token)
    assert limit_reached?(view) == true, "the socket is above a limit, but it is counted"
    html = render(view)
    assert html =~ @limit_text
    refute html =~ "Signed in as"
    view
  end

  # Returns when the slots of the LiveView are free: the owner of the slots sees the end of the
  # process a short time after the test does.
  defp close(view, reason) do
    limited? = limit_reached?(view)
    before = LiveLimits.socket_count()
    stop_and_wait([view.pid], reason)
    expected = if limited?, do: before, else: before - 1
    wait_until(fn -> LiveLimits.socket_count() == expected end)
    sync_registry()
  end

  # A partition of the Registry frees all slots of a process in one step. A call to it returns
  # after this step.
  defp sync_registry do
    for {_id, pid, _type, _modules} <- Supervisor.which_children(LiveLimits.Registry),
        is_pid(pid),
        do: :sys.get_state(pid)
  end

  defp stop_and_wait(pids, reason) do
    refs = for pid <- pids, do: {pid, Process.monitor(pid)}
    for pid <- pids, do: Process.exit(pid, reason)

    for {pid, ref} <- refs,
        do: assert_receive({:DOWN, ^ref, :process, ^pid, _reason}, @timeout)
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not true after 5 s")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  # --- helpers: many mounts at the same time --------------------------------------------------------

  # One process for each token. All of them mount at the same time and then stay.
  defp mount_at_once(tokens) do
    test = self()

    pids =
      for token <- tokens do
        session = session_for(token)

        spawn_link(fn ->
          send(test, {:ready, self()})

          receive do
            :go -> :ok
          end

          send(test, {:mounted, self(), mount_socket(session)})
          Process.sleep(:infinity)
        end)
      end

    for pid <- pids, do: assert_receive({:ready, ^pid}, @timeout)
    for pid <- pids, do: send(pid, :go)

    for {pid, token} <- Enum.zip(pids, tokens) do
      assert_receive {:mounted, ^pid, counted?}, @timeout
      %{pid: pid, token: token, counted?: counted?}
    end
  end

  # As the LiveView channel does it for a connected socket.
  defp mount_socket(session) do
    socket = %Socket{
      transport_pid: self(),
      private: %{live_temp: %{}, lifecycle: %Lifecycle{}}
    }

    {:cont, socket} = MqttLensWeb.Auth.on_mount(:require_session, %{}, session, socket)
    not Map.get(socket.assigns, :limit_reached, false)
  end

  defp stop_mounted(mounted) do
    mounted |> Enum.map(& &1.pid) |> stop_and_wait(:kill)
    sync_registry()
  end

  # --- helpers: heap, log and metrics -----------------------------------------------------------------

  defp heap_limit(pid) do
    {:garbage_collection, info} = Process.info(pid, :garbage_collection)
    info[:max_heap_size]
  end

  defp assert_same_heap_limit(counted, limited) do
    expected = heap_limit(counted.pid)
    assert %{kill: true, include_shared_binaries: true, size: size} = expected
    assert size > 0
    assert heap_limit(limited.pid) == expected
  end

  defp metrics do
    conn = Phoenix.ConnTest.dispatch(build_conn(), MqttLensWeb.OpsEndpoint, :get, "/metrics")
    response(conn, 200)
  end

  defp attach_log_probe do
    id = :mqtt_lens_live_limits_user_log_probe
    level = Logger.level()
    Logger.configure(level: :debug)
    :ok = :logger.add_handler(id, LogProbe, %{config: %{pid: self()}})

    on_exit(fn ->
      :logger.remove_handler(id)
      Logger.configure(level: level)
    end)
  end

  # The full log events with their metadata, and the text of the messages.
  defp log_texts(acc \\ []) do
    receive do
      {:log_probe, event} ->
        full = inspect(event, limit: :infinity, printable_limit: :infinity)
        log_texts([full <> message_text(event) | acc])
    after
      100 -> acc
    end
  end

  defp message_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp message_text(%{msg: {:report, _report}}), do: ""

  defp message_text(%{msg: {format, args}}),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()
end
