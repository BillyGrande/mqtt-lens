defmodule MqttLensWeb.LiveLimitsTest.ProbeLive do
  @moduledoc false
  # A LiveView with the same on_mount as the live_session :authenticated. It
  # counts the "ping" events that reach handle_event, so the tests can see
  # which events the limit hook lets through.
  use Phoenix.LiveView

  on_mount {MqttLensWeb.Auth, :require_session}

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, :pings, 0)}

  @impl true
  def render(assigns), do: ~H"<p>probe {@pings}</p>"

  @impl true
  def handle_event("ping", _params, socket), do: {:noreply, update(socket, :pings, &(&1 + 1))}
end

defmodule MqttLensWeb.LiveLimitsTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end

defmodule MqttLensWeb.LiveLimitsTest do
  @moduledoc """
  Tests of `MqttLensWeb.LiveLimits` (ml-dek.6, criteria 1 to 6).

  Specs: features/web-security.md ("Request limits": LiveView events per
  socket, sockets per session, sockets in total), architecture/observability.md
  (`rate_limited` with sub, the LiveView sockets metric),
  architecture/threat-model.md (T8). Owner decision D3 (2026-12-12): over the
  socket limit, the LiveView mounts with the fixed text
  "Too many open tabs. Close a tab and reload.", with no Dispatcher
  subscription, no Store read, no redirect and no new route. After 10 s of
  event excess, the app logs `rate_limited` and then stops the LiveView.

  Contract under test:

    * `MqttLensWeb.Auth.on_mount(:require_session, ...)` calls `LiveLimits`
      after the session check, only for a connected socket. The live_session
      on_mount list stays `[{MqttLensWeb.Auth, :require_session}]`.
    * Config: `config :mqtt_lens, MqttLensWeb.LiveLimits, opts`, read at
      run time. Keys and defaults:
        - `events_per_second` (20): events per socket in one 1 000 ms window.
          The events above the limit do not reach `handle_event`.
        - `excess_disconnect_ms` (10 000): when the excess continues for this
          time (each window has an excess, with no window between them that
          has no excess), the app logs `rate_limited` (log metadata
          `event: :rate_limited` and the `sub` of the session; no event
          parameter value) and the LiveView process stops.
        - `sockets_per_session` (4) and `sockets_total` (200).
        - `clock` (a 0-arity function that returns the time in
          milliseconds; default monotonic time). The tests inject it.
    * `LiveLimits.socket_count/0` gives the number of counted sockets in
      total, and `LiveLimits.socket_count/1` gives the number for one
      `live_socket_id` (the LiveView sockets metric).
    * A socket over a limit is not counted. It mounts and shows the D3 text.
      It does not subscribe to the Dispatcher topic and calls no function of
      `MqttLens.Store`. When a counted socket closes, the count goes down.
    * The static render (not connected) is not counted.

  Not async: the tests replace the registered process
  `MqttLens.Auth.Sessions`, change the application env and count the
  sockets of the whole node.
  """
  use MqttLensWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.LiveLimitsTest.LogProbe
  alias MqttLensWeb.LiveLimitsTest.ProbeLive

  @limit_text "Too many open tabs. Close a tab and reload."
  @dispatcher_topic "mqtt_lens:messages"
  @secret_param "PARAM-VALUE-do-not-log-4711"

  setup do
    original = Application.get_env(:mqtt_lens, LiveLimits)

    on_exit(fn ->
      if original,
        do: Application.put_env(:mqtt_lens, LiveLimits, original),
        else: Application.delete_env(:mqtt_lens, LiveLimits)
    end)

    %{clock: start_test_sessions()}
  end

  # --- helpers -----------------------------------------------------------------

  defp set_limits(opts), do: Application.put_env(:mqtt_lens, LiveLimits, opts)

  # An event clock for LiveLimits (milliseconds). Independent of the session clock.
  defp event_clock do
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, 5_000_000)
    {clock, fn -> :atomics.get(clock, 1) end}
  end

  defp event_time(clock, offset_ms), do: :atomics.put(clock, 1, 5_000_000 + offset_ms)

  defp pings(view), do: :sys.get_state(view.pid).socket.assigns.pings

  defp ping(view, n, params \\ %{}) do
    for _ <- 1..n//1, do: render_hook(view, "ping", params)
    :ok
  end

  # Sends `n` events, but the LiveView can stop on one of them.
  defp ping_until_down(view, n, params) do
    Process.flag(:trap_exit, true)

    for _ <- 1..n//1 do
      try do
        render_hook(view, "ping", params)
      catch
        :exit, _ -> :down
      end
    end

    :ok
  end

  defp open_tab(token), do: live(logged_in_conn(token), "/")

  defp open_tabs(token, n) do
    for _ <- 1..n//1 do
      {:ok, view, html} = open_tab(token)
      assert html =~ "Signed in as"
      refute html =~ @limit_text
      view
    end
  end

  # The test client proxy is linked to the test process: trap exits, so the
  # end of the proxy does not stop the test.
  defp close_tab(view) do
    Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)
    Process.exit(view.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000
  end

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not true after 500 ms")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  defp pubsub_topics(pid), do: Registry.keys(MqttLens.PubSub, pid)

  # Traces the calls to MqttLens.Store in all processes that start after this
  # call, in an own trace session (other tracers are not changed).
  defp trace_store_calls do
    session = :trace.session_create(:live_limits_store_probe, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    _ = :trace.function(session, {MqttLens.Store, :_, :_}, true, [:local])
    _ = :trace.process(session, :new_processes, true, [:call])
    session
  end

  defp store_calls(acc \\ []) do
    receive do
      {:trace, _pid, :call, {MqttLens.Store, _fun, _args} = mfa} -> store_calls([mfa | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp attach_log_probe do
    id = :mqtt_lens_live_limits_log_probe
    level = Logger.level()
    Logger.configure(level: :info)
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, LogProbe, %{config: %{pid: self()}})

    on_exit(fn ->
      :logger.remove_handler(id)
      Logger.configure(level: level)
    end)
  end

  defp rate_limited_events(acc \\ []) do
    receive do
      {:log_probe, %{meta: %{event: :rate_limited}} = event} -> rate_limited_events([event | acc])
      {:log_probe, _other} -> rate_limited_events(acc)
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp event_text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  defp event_text(%{msg: {format, args}}),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()

  # --- criterion 1: events per socket ------------------------------------------

  describe "events per socket (criterion 1)" do
    test "the events above 20 in one second do not reach handle_event" do
      {clock, now} = event_clock()
      set_limits(clock: now)
      {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), ProbeLive)

      event_time(clock, 0)
      ping(view, 25)
      assert pings(view) == 20

      event_time(clock, 999)
      ping(view, 3)
      assert pings(view) == 20
    end

    test "20 events in one second all reach handle_event" do
      {clock, now} = event_clock()
      set_limits(clock: now)
      {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), ProbeLive)

      event_time(clock, 0)
      ping(view, 20)
      assert pings(view) == 20
    end

    test "the next second has a new budget of 20 events" do
      {clock, now} = event_clock()
      set_limits(clock: now)
      {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), ProbeLive)

      event_time(clock, 0)
      ping(view, 25)
      event_time(clock, 1_000)
      ping(view, 25)

      assert pings(view) == 40
      assert Process.alive?(view.pid)
    end

    test "each socket has its own budget" do
      {clock, now} = event_clock()
      set_limits(clock: now)
      token = create_session!()
      {:ok, one, _html} = live_isolated(logged_in_conn(token), ProbeLive)
      {:ok, two, _html} = live_isolated(logged_in_conn(token), ProbeLive)

      event_time(clock, 0)
      ping(one, 25)
      ping(two, 5)

      assert pings(one) == 20
      assert pings(two) == 5
    end

    test "the limit option events_per_second is used" do
      {clock, now} = event_clock()
      set_limits(clock: now, events_per_second: 3)
      {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), ProbeLive)

      event_time(clock, 0)
      ping(view, 5)
      assert pings(view) == 3
    end
  end

  # --- criterion 2: disconnect after 10 s of excess ------------------------------

  describe "disconnect after continued excess (criterion 2)" do
    test "excess for 10 s stops the LiveView and logs rate_limited with sub, no param value" do
      attach_log_probe()
      {clock, now} = event_clock()
      set_limits(clock: now)
      token = create_session!(%{sub: "user-rl-1"})
      {:ok, view, _html} = live_isolated(logged_in_conn(token), ProbeLive)
      ref = Process.monitor(view.pid)
      params = %{"value" => @secret_param}

      for second <- 0..9 do
        event_time(clock, second * 1_000)
        ping(view, 21, params)
      end

      assert Process.alive?(view.pid), "the LiveView stopped before 10 s of excess"
      assert rate_limited_events() == []

      for second <- 10..11 do
        event_time(clock, second * 1_000)
        ping_until_down(view, 21, params)
      end

      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000

      assert [event | _] = rate_limited_events()
      text = event_text(event)
      assert event.meta[:sub] == "user-rl-1" or text =~ "user-rl-1"

      meta_values = Enum.map(event.meta, fn {_key, value} -> inspect(value, limit: :infinity) end)
      refute text =~ @secret_param
      for value <- meta_values, do: refute(value =~ @secret_param)
      refute text =~ token
      for value <- meta_values, do: refute(value =~ token)
    end

    test "the option excess_disconnect_ms is used" do
      {clock, now} = event_clock()
      set_limits(clock: now, excess_disconnect_ms: 2_000)
      {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), ProbeLive)
      ref = Process.monitor(view.pid)

      for second <- 0..3 do
        event_time(clock, second * 1_000)
        ping_until_down(view, 21, %{})
      end

      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000
    end

    test "a window with no excess resets the excess time" do
      {clock, now} = event_clock()
      set_limits(clock: now)
      {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), ProbeLive)
      ref = Process.monitor(view.pid)

      event_time(clock, 0)
      ping(view, 21)

      event_time(clock, 5_000)
      ping(view, 5)

      for second <- 6..14 do
        event_time(clock, second * 1_000)
        ping(view, 21)
      end

      refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 100
      assert Process.alive?(view.pid)
    end

    test "events at the limit for more than 10 s do not stop the LiveView" do
      {clock, now} = event_clock()
      set_limits(clock: now)
      {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), ProbeLive)
      ref = Process.monitor(view.pid)

      for second <- 0..12 do
        event_time(clock, second * 1_000)
        ping(view, 20)
      end

      refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 100
      assert pings(view) == 13 * 20
    end
  end

  # --- criterion 3: sockets per session -------------------------------------------

  describe "sockets per session (criterion 3)" do
    test "the fifth socket of a session gets the D3 text, no Dispatcher subscription, no Store read" do
      token = create_session!()
      _views = open_tabs(token, 4)
      assert LiveLimits.socket_count(socket_id(token)) == 4

      trace_store_calls()
      {:ok, view, html} = open_tab(token)

      assert html =~ @limit_text
      refute html =~ "Signed in as"
      assert render(view) =~ @limit_text
      refute @dispatcher_topic in pubsub_topics(view.pid)
      assert store_calls() == []
      assert LiveLimits.socket_count(socket_id(token)) == 4
    end

    test "the trace probe sees a Store call (self-check of the test)" do
      trace_store_calls()
      task = Task.async(fn -> MqttLens.Store.topics() end)
      Task.await(task)

      assert [{MqttLens.Store, :topics, _args} | _] = store_calls()
    end

    test "the four sockets under the limit mount normally" do
      token = create_session!()
      views = open_tabs(token, 4)

      for view <- views, do: assert(render(view) =~ "Signed in as")
    end

    test "another session is not limited by the sockets of the first session" do
      token = create_session!()
      other = create_session!(%{sub: "user-2"})
      _views = open_tabs(token, 4)

      {:ok, _view, html} = open_tab(other)

      assert html =~ "Signed in as"
      refute html =~ @limit_text
    end

    test "when a socket closes, a new socket of the session can mount" do
      token = create_session!()
      [first | _] = open_tabs(token, 4)

      close_tab(first)
      wait_until(fn -> LiveLimits.socket_count(socket_id(token)) == 3 end)

      {:ok, _view, html} = open_tab(token)
      assert html =~ "Signed in as"
      refute html =~ @limit_text
    end

    test "a limited socket is not counted, so it does not block a later socket" do
      token = create_session!()
      [first | _] = open_tabs(token, 4)
      {:ok, limited, html} = open_tab(token)
      assert html =~ @limit_text

      close_tab(first)
      wait_until(fn -> LiveLimits.socket_count(socket_id(token)) == 3 end)
      assert Process.alive?(limited.pid)

      {:ok, _view, html} = open_tab(token)
      assert html =~ "Signed in as"
    end

    test "the limited socket does not redirect" do
      token = create_session!()
      _views = open_tabs(token, 4)

      assert {:ok, _view, _html} = open_tab(token)
    end

    test "the option sockets_per_session is used" do
      set_limits(sockets_per_session: 1)
      token = create_session!()
      _views = open_tabs(token, 1)

      {:ok, _view, html} = open_tab(token)
      assert html =~ @limit_text
    end
  end

  # --- criterion 4: sockets in total ------------------------------------------------

  describe "sockets in total (criterion 4)" do
    test "the socket above the total limit gets the D3 text" do
      set_limits(sockets_total: 3)

      tokens = for n <- 1..3, do: create_session!(%{sub: "user-t#{n}"})
      for token <- tokens, do: open_tabs(token, 1)
      assert LiveLimits.socket_count() == 3

      trace_store_calls()
      {:ok, view, html} = open_tab(create_session!(%{sub: "user-t4"}))

      assert html =~ @limit_text
      refute html =~ "Signed in as"
      refute @dispatcher_topic in pubsub_topics(view.pid)
      assert store_calls() == []
      assert LiveLimits.socket_count() == 3
    end

    test "the default total limit is 200" do
      Application.delete_env(:mqtt_lens, LiveLimits)

      assert LiveLimits.socket_count() == 0
      tokens = for n <- 1..50, do: create_session!(%{sub: "user-d#{n}"})
      for token <- tokens, do: open_tabs(token, 4)
      assert LiveLimits.socket_count() == 200

      {:ok, _view, html} = open_tab(create_session!(%{sub: "user-d51"}))
      assert html =~ @limit_text
    end

    test "when a socket closes, a socket of another session can mount" do
      set_limits(sockets_total: 2)

      [first, _second] =
        for n <- 1..2, do: hd(open_tabs(create_session!(%{sub: "user-c#{n}"}), 1))

      close_tab(first)
      wait_until(fn -> LiveLimits.socket_count() == 1 end)

      {:ok, _view, html} = open_tab(create_session!(%{sub: "user-c3"}))
      assert html =~ "Signed in as"
    end
  end

  # --- criterion 5: the static render ---------------------------------------------

  describe "static render (criterion 5)" do
    test "the static render does not count as a socket" do
      token = create_session!()

      for _ <- 1..6 do
        conn = get(logged_in_conn(token), "/")
        assert html_response(conn, 200) =~ "Signed in as"
      end

      assert LiveLimits.socket_count(socket_id(token)) == 0
      assert LiveLimits.socket_count() == 0

      _views = open_tabs(token, 4)
      assert LiveLimits.socket_count(socket_id(token)) == 4
    end
  end

  # --- criterion 6: the on_mount list -------------------------------------------------

  describe "on_mount list (criterion 6)" do
    test "the live_session on_mount list is only {MqttLensWeb.Auth, :require_session}" do
      routes =
        for %{metadata: %{phoenix_live_view: live}} <- MqttLensWeb.Router.__routes__(),
            do: live

      assert routes != []

      for {_module, _action, _opts, live_session} <- routes do
        ids = live_session.extra |> Map.get(:on_mount, []) |> Enum.map(& &1.id)
        assert ids == [{MqttLensWeb.Auth, :require_session}]
      end
    end
  end
end
