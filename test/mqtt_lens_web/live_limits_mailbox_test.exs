defmodule MqttLensWeb.LiveLimitsMailboxTest.GateLive do
  @moduledoc false
  # A LiveView with the same on_mount as the live_session :authenticated. The test opens a
  # gate for each "gate" event, so an event is slow with no use of time. "ping" is fast.
  use Phoenix.LiveView

  on_mount {MqttLensWeb.Auth, :require_session}

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, :pings, 0)}

  @impl true
  def render(assigns), do: ~H"<p>gate {@pings}</p>"

  @impl true
  def handle_event("ping", _params, socket), do: {:noreply, update(socket, :pings, &(&1 + 1))}

  def handle_event("gate", _params, socket) do
    send(MqttLensWeb.LiveLimitsMailboxTest, {:gate, self()})

    receive do
      :open_gate -> {:noreply, socket}
    end
  end
end

defmodule MqttLensWeb.LiveLimitsMailboxTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end

defmodule MqttLensWeb.LiveLimitsMailboxTest do
  @moduledoc """
  The limits of the events that wait in the mailbox of a LiveView (ml-y05.35.2.1).

  Specs: features/web-security.md ("Request limits"), architecture/resource-safety.md
  ("Process limits"), architecture/threat-model.md (T6, T8).

  ## Contract

    * A LiveView with too many waiting events stops when it reads its next event. That
      event does not run. This is not related to the time and to `events_per_second`.
    * The tests do not fix the number, only its range: 200 waiting events stop the LiveView,
      60 waiting events do not. 60 is about two seconds of a key that repeats. Also 60
      waiting Dispatcher batches do not stop it: the page drops them and does a resync.
    * The app logs `rate_limited` one time (metadata `event: :rate_limited` and the `sub`),
      with no value of an event.
    * The heap limit of `TopicsLive` also counts the binaries that a process refers to
      (`include_shared_binaries`). The frames of waiting events are such binaries. The VM does
      not count them with `message_queue_data: :off_heap`.
    * A user who types a filter fast on a page with 50 000 topics stays connected.

  ## How a test fills the mailbox

  The LiveView is a real process with its real mailbox. The test makes each event as the
  transport does: it decodes a full text frame with the serializer of the socket. Then the
  strings of the event refer to the full frame. The LiveView is busy because of a closed gate
  (`GateLive`) or `:sys.suspend/1`, so the results do not depend on the speed of the computer.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, change the application env and the log level.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.LiveLimitsMailboxTest.GateLive
  alias MqttLensWeb.LiveLimitsMailboxTest.LogProbe
  alias Phoenix.Socket.V2.JSONSerializer

  @moduletag :capture_log

  @too_many 200
  @normal 60
  @timeout 10_000

  @mebibyte 1024 * 1024
  @heap_limit 64 * @mebibyte
  # Almost the largest frame of the /live socket (65 536 bytes with its header).
  @pad_bytes 65_000

  @secret "SECRET-VALUE-do-not-log-4711"

  setup do
    original = Application.fetch_env(:mqtt_lens, LiveLimits)
    Application.delete_env(:mqtt_lens, LiveLimits)

    on_exit(fn ->
      case original do
        {:ok, old} -> Application.put_env(:mqtt_lens, LiveLimits, old)
        :error -> Application.delete_env(:mqtt_lens, LiveLimits)
      end
    end)

    # The test client is linked to the test, and it stops with its LiveView.
    Process.flag(:trap_exit, true)
    Process.register(self(), __MODULE__)
    start_test_sessions()
    start_test_store()
    attach_log_probe()
    :ok
  end

  # --- criterion 1 ---------------------------------------------------------------------

  describe "too many waiting events (criterion 1)" do
    test "the LiveView stops before the next slow event runs" do
      view = open_gate_live()
      send_events(view, "gate", @too_many)
      assert_receive {:gate, pid}, @timeout
      assert pid == view.pid
      assert queue_len(view) >= @too_many - 1

      send(view.pid, :open_gate)

      receive do
        {:DOWN, ref, :process, _pid, _reason} when ref == view.ref -> :ok
        {:gate, _pid} -> flunk("the next slow event runs while #{queue_len(view)} events wait")
      after
        @timeout -> flunk("the LiveView did not stop")
      end
    end

    test "the limit is also there after the event limit of the same second" do
      # One window for the full test, so the events after the first 20 are ignored.
      Application.put_env(:mqtt_lens, LiveLimits, clock: fn -> 5_000_000 end)
      view = open_gate_live()
      send_events(view, "ping", 25)
      assert sync(view).socket.assigns.pings == 20

      while_busy(view, fn -> send_events(view, "ping", @too_many) end)

      assert_stopped(view)
    end

    test "the topic page stops, an other page of the session does not, and a new page opens" do
      token = create_session!(%{scope: scope(["#"])})
      put_message!("site/a", "1")
      view = open_page(token)
      other = open_page(token)

      while_busy(view, fn -> send_filters(view, List.duplicate("site/#", @too_many)) end)

      assert_stopped(view)
      send_filters(other, ["site/#"])
      assert sync(other).socket.assigns.filter == "site/#"
      assert open_page(token) |> sync() |> tree_nodes() == ["site"]
    end
  end

  # --- criterion 2 ---------------------------------------------------------------------

  describe "the memory of waiting events (criterion 2)" do
    test "the heap limit of the topic page counts the binaries" do
      view = open_page(create_session!(%{scope: scope(["#"])}))
      {:garbage_collection, info} = Process.info(view.pid, :garbage_collection)

      assert %{include_shared_binaries: true, kill: true, error_logger: true, size: size} =
               info[:max_heap_size]

      assert size > 0 and size * :erlang.system_info(:wordsize) <= @heap_limit
    end

    # The page does not run, so only the heap limit can stop it. The VM checks this limit at a
    # garbage collection. The first one moves the waiting messages to the heap, the second
    # one counts them. Criterion 4 too: this end has a log line.
    test "waiting frames above the heap limit stop the page, and the log has no value" do
      view = open_page(create_session!(%{scope: scope(["#"])}))
      :ok = :sys.suspend(view.pid)
      count = div(@heap_limit, @pad_bytes) + 100
      pad = @secret <> String.duplicate("p", @pad_bytes - byte_size(@secret))

      send_filters(view, List.duplicate(@secret <> "/#", count), pad)
      for _ <- 1..2, do: :erlang.garbage_collect(view.pid)

      assert_receive {:DOWN, ref, :process, _pid, _reason} when ref == view.ref,
                     1_000,
                     "#{div(count * @pad_bytes, @mebibyte)} MiB of frames wait, and the page runs"

      events = log_events()
      assert Enum.any?(events, &(inspect_all(&1) =~ "maximum heap size reached"))
      refute_secret(events)
    end
  end

  # --- criterion 3 ---------------------------------------------------------------------

  describe "a normal user (criterion 3)" do
    # Long names, because the heap limit also counts the names that the page reads.
    test "a filter that is typed fast with 50 000 topics does not stop the page" do
      for n <- 1..50_000 do
        name = "building-#{rem(n, 40)}/floor-#{rem(n, 9)}/device-#{n}/"
        store!(name <> String.duplicate("x", 200 - byte_size(name)))
      end

      assert length(Store.topics()) == 50_000
      view = open_page(create_session!(%{scope: scope(["#"])}))
      filter = "building-7/floor-1/+/#"
      typed = for n <- 1..String.length(filter), do: String.slice(filter, 0, n)

      # Type, delete and type again: 14 keys in one second, each key sends one event.
      for text <- typed ++ Enum.reverse(typed) do
        send_filters(view, [text])
        Process.sleep(70)
      end

      assert_works(view, "building-7/#", ["building-7"])
    end

    test "60 waiting events do not stop the page" do
      put_message!("site/a", "1")
      put_message!("lab/a", "1")
      view = open_page(create_session!(%{scope: scope(["#"])}))

      while_busy(view, fn ->
        send_filters(view, for(n <- 1..@normal, do: String.duplicate("s", n)))
      end)

      assert_works(view, "site/#", ["site"])
    end

    test "an event before 60 waiting batches runs, and the page does a resync" do
      %{seq: seq} = put_message!("site/a", "1")
      put_message!("lab/a", "1")
      view = open_page(create_session!(%{scope: scope(["#"])}))

      while_busy(view, fn ->
        send_filters(view, ["lab/#"])

        for _ <- 1..@normal do
          message = {:mqtt_lens, :batch, [{"site/a", seq}]}
          :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
        end
      end)

      assert sync(view).socket.assigns.filter == "lab/#"
      assert_works(view, "site/#", ["site"])
    end
  end

  # --- criterion 4 ---------------------------------------------------------------------

  describe "the log (criterion 4)" do
    test "the end is one rate_limited line with the sub and no value of an event" do
      token = create_session!(%{sub: "user-mailbox-1", scope: scope(["#"])})
      view = open_page(token)

      while_busy(view, fn ->
        send_filters(view, List.duplicate(@secret <> "/#", @too_many), @secret)
      end)

      assert_stopped(view)
      events = log_events()

      assert [event] = Enum.filter(events, &match?(%{meta: %{event: :rate_limited}}, &1))
      assert event.meta[:sub] == "user-mailbox-1"
      refute_secret(events)
      refute inspect_all(events) =~ token
    end
  end

  # --- pages ---------------------------------------------------------------------------

  defp open_page(token) do
    {:ok, view, html} = live(logged_in_conn(token), "/")
    assert html =~ "Signed in as"
    watch(view)
  end

  defp open_gate_live do
    {:ok, view, _html} = live_isolated(logged_in_conn(create_session!()), GateLive)
    watch(view)
  end

  defp watch(view) do
    %{topic: topic} = :sys.get_state(view.pid)
    %{pid: view.pid, topic: topic, ref: Process.monitor(view.pid)}
  end

  # The state after all messages that wait now.
  defp sync(view), do: :sys.get_state(view.pid, @timeout)

  defp queue_len(view) do
    case Process.info(view.pid, :message_queue_len) do
      {:message_queue_len, n} -> n
      nil -> 0
    end
  end

  # The messages of `fun` all wait before the LiveView reads the first one.
  defp while_busy(view, fun) do
    :ok = :sys.suspend(view.pid)
    fun.()
    :ok = :sys.resume(view.pid)
  end

  # The LiveView stops on a waiting event, so it never answers a later call.
  defp assert_stopped(view) do
    try do
      sync(view)
    catch
      :exit, _reason -> :stopped
    end

    assert_receive {:DOWN, ref, :process, _pid, _reason} when ref == view.ref,
                   500,
                   "the LiveView read all waiting events and did not stop"
  end

  # The page is the same process, and it runs the next filter of the user.
  defp assert_works(view, filter, nodes) do
    sync(view)
    # A new window of the event limit.
    Process.sleep(1_050)
    send_filters(view, [filter])
    state = sync(view)

    assert state.socket.assigns.filter == filter
    assert tree_nodes(state) == nodes
    refute_received {:DOWN, _ref, :process, _pid, _reason}
    refute Enum.any?(log_events(), &match?(%{meta: %{event: :rate_limited}}, &1))
  end

  defp tree_nodes(state), do: Enum.map(state.socket.assigns.tree.nodes, & &1.node)

  defp store!(topic),
    do: {:ok, _seq} = Store.put(%{topic: topic, payload: "1", retain: false, qos: 0})

  # --- events --------------------------------------------------------------------------

  defp send_events(view, event, count) do
    for _ <- 1..count,
        do: send_frame(view, %{"type" => "click", "event" => event, "value" => %{}})

    :ok
  end

  # As the filter form sends them. `pad` makes the frame larger. It is not in the parameters.
  defp send_filters(view, filters, pad \\ "") do
    for filter <- filters do
      value = URI.encode_query(%{"filter" => filter})

      send_frame(view, %{
        "type" => "form",
        "event" => "set_filter",
        "value" => value,
        "pad" => pad
      })
    end

    :ok
  end

  defp send_frame(view, payload) do
    ref = "mailbox-#{System.unique_integer([:positive])}"
    frame = Jason.encode!(["1", ref, view.topic, "event", payload])
    send(view.pid, JSONSerializer.decode!(frame, opcode: :text))
  end

  # --- log -----------------------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_live_limits_mailbox_probe
    level = Logger.level()
    Logger.configure(level: :info)
    :ok = :logger.add_handler(id, LogProbe, %{config: %{pid: self()}})

    on_exit(fn ->
      :logger.remove_handler(id)
      Logger.configure(level: level)
    end)
  end

  defp log_events(acc \\ []) do
    receive do
      {:log_probe, event} -> log_events([event | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp refute_secret(events), do: refute(inspect_all(events) =~ @secret)

  # Charlists as text, because the log events of the VM have them.
  defp inspect_all(term),
    do: inspect(term, limit: :infinity, printable_limit: :infinity, charlists: :as_charlists)
end
