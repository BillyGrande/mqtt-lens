defmodule MqttLens.BrokerPartialRefusalTest do
  @moduledoc """
  Tests of the readable state of `MqttLens.Broker` when the broker refuses only some of the
  subscribe roots (ml-y05.35.3.4, criteria 2 to 5).
  `test/mqtt_lens_web/live/topics_live_partial_notice_test.exs` has the tests of the page.

  Spec: features/broker-ingest.md ("Subscriptions").

  ## Contract (the criteria do not name these, the tests fix them)

  `test/mqtt_lens/broker_status_test.exs` fixes that `Broker.status/0` is `:connected` when the
  broker refuses only one of the roots, and that a change message has only the state atom. So
  the new state has its own function:

    * `MqttLens.Broker.partly_refused?/0` returns `true` when the connection is up and, at its
      subscribe, the broker accepted one root or more and refused one or more. In all other
      states it returns `false`. Also with no `Broker` process, with a `Broker` that has no
      result yet, and with a `Broker` that stopped or was killed.
    * It returns only `true` or `false`. It never waits for the `Broker`, never sends it a
      message and never raises.
    * There is no new message. The value can change only together with `Broker.status/0`,
      because each new subscribe comes after a lost connection. `partly_refused?/0` gives the
      new value before the `{:broker_status, status}` message of that change goes out.

  ## Not fixed by these tests

    * The value for a `Broker` that is busy while its connection is up. Both `true` (the last
      known state) and `false` pass.
    * Two reads, `status/0` and then `partly_refused?/0`, are not one read. The state can change
      between them, so a reader must use the second value only when the first is `:connected`.

  Not async: the `Broker`, the `Store` and the control process of the fake client have
  registered names.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.FakeMqttClient
  alias MqttLens.Store
  alias MqttLensWeb.StoreFixtures

  @endpoint MqttLensWeb.OpsEndpoint

  @moduletag :capture_log

  @host "broker-host-77c2.example.org"
  @client_id "lens-client-5e0a"
  @root_a "root-name-5d1e/#"
  @root_b "root-name-9c2a/#"
  @root_c "root-name-3f70/#"
  @roots [@root_a, @root_b, @root_c]

  @refuse_all Map.new(@roots, &{&1, 0x87})
  # Each partial result: the first, the middle and the last root, and two of the three.
  @partial [
    %{@root_a => 0x87},
    %{@root_b => 0x80},
    %{@root_c => 0x8F},
    %{@root_a => 0x87, @root_c => 0x80}
  ]

  @connection_event [:mqtt_lens, :broker, :connection]
  @connected_metric "mqtt_lens_broker_connected"

  # The reason code 0x8B is "server shutting down".
  @shutting_down 0x8B
  @reads 200
  # Much more than 200 reads of a table need, and less than 200 calls with a timeout of 10 ms.
  @reads_ms 2_000

  defmodule TestDispatcher do
    @moduledoc false
    @test_process MqttLens.BrokerPartialRefusalTest.TestProcess
    def test_process, do: @test_process
    def push(topic, seq), do: send(@test_process, {:pushed, topic, seq})
  end

  defmodule AskingClient do
    @moduledoc false
    # Each call blocks the Broker until the test gives the answer.
    @behaviour MqttLens.Broker.Client

    @impl true
    def connect(_opts), do: ask(:connect)

    @impl true
    def subscribe(_client, _topics), do: ask(:subscribe)

    @impl true
    def disconnect(_client), do: :ok

    defp ask(call) do
      send(TestDispatcher.test_process(), {:asked, call, self()})

      receive do
        {:answer, ^call, answer} -> answer
      end
    end
  end

  setup do
    Process.register(self(), TestDispatcher.test_process())
    StoreFixtures.start_test_store()
    start_supervised!({FakeMqttClient, test_pid: self()})
    :ok
  end

  # --- helpers -----------------------------------------------------------------------

  defp start_broker(roots, client_module \\ FakeMqttClient) do
    args = [
      broker: %{
        host: @host,
        port: 1883,
        tls: false,
        ca_file: nil,
        anonymous: true,
        username: nil,
        password: nil,
        protocol_version: "5.0",
        client_id: @client_id,
        subscribe_roots: roots
      },
      limits: Limits.load!(%{}),
      store: Store,
      dispatcher: TestDispatcher,
      client: client_module
    ]

    # A Broker that waits for an answer of the AskingClient does not stop on a shutdown.
    start_supervised!(
      Supervisor.child_spec({Broker, args}, restart: :temporary, shutdown: :brutal_kill)
    )
  end

  # A Broker with the result `suback` of its first subscribe.
  defp start_with(suback, roots \\ @roots) do
    FakeMqttClient.set_suback(suback)
    broker = start_broker(roots)
    assert_receive {:fake_mqtt, :subscribe, _client, _topics}, 2_000
    sync(broker)
    broker
  end

  # A :sys call is handled after all messages that are already in the mailbox.
  defp sync(broker), do: _ = :sys.get_state(broker, 30_000)

  # The results of all connects from now on.
  defp set_connects(result) do
    results = if result == :ok, do: [], else: List.duplicate(result, 10_000)
    Agent.update(FakeMqttClient.Control, &%{&1 | connect_results: results})
  end

  defp client(broker), do: :sys.get_state(broker, 30_000).client

  # The connection ends. All new attempts fail.
  defp lose_connection(broker) do
    set_connects({:error, :econnrefused})
    client = client(broker)
    ref = Process.monitor(client)
    FakeMqttClient.server_disconnect(client, @shutting_down)
    assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 2_000
    sync(broker)
  end

  # A new connection now, and not at the end of the backoff. The message is the one of the
  # reconnect timer. The timer itself has no effect on a connection that is up.
  defp connect_again(broker, suback) do
    FakeMqttClient.set_suback(suback)
    set_connects(:ok)
    send(broker, :reconnect)
    sync(broker)
  end

  defp reconnect(broker, suback) do
    if client(broker), do: lose_connection(broker)
    connect_again(broker, suback)
  end

  # The different results of many reads.
  defp read_many do
    task = Task.async(fn -> for _ <- 1..@reads, uniq: true, do: Broker.partly_refused?() end)

    case Task.yield(task, @reads_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, values} -> values
      nil -> flunk("#{@reads} reads of the state took more than #{@reads_ms} ms")
    end
  end

  # All status messages in the mailbox, oldest first.
  defp status_messages do
    receive do
      {:broker_status, status} -> [status | status_messages()]
    after
      0 -> []
    end
  end

  # --- the state ---------------------------------------------------------------------

  describe "partly_refused?/0" do
    test "is true when the broker refuses one or more of the roots, but not all" do
      for suback <- @partial do
        start_with(suback)
        assert Broker.partly_refused?() === true, "SUBACK #{inspect(suback)}"
        assert Broker.status() == :connected
        :ok = stop_supervised(Broker)
      end
    end

    test "is false when the broker accepts all roots, with each QoS" do
      for suback <- [%{}, %{@root_a => 1, @root_b => 2}] do
        start_with(suback)
        assert Broker.partly_refused?() === false
        assert Broker.status() == :connected
        :ok = stop_supervised(Broker)
      end
    end

    test "is false when the broker refuses all roots, also with only one root" do
      start_with(@refuse_all)
      assert Broker.partly_refused?() === false
      assert Broker.status() == :refused
      :ok = stop_supervised(Broker)

      start_with(%{@root_a => 0x87}, [@root_a])
      assert Broker.partly_refused?() === false
      assert Broker.status() == :refused
    end

    test "is false while the connection is lost" do
      broker = start_with(%{@root_b => 0x87})
      assert Broker.partly_refused?() === true

      lose_connection(broker)
      assert Broker.partly_refused?() === false
      assert Broker.status() == :not_connected
    end

    test "follows each new result after a reconnect" do
      broker = start_with(%{})

      for {suback, partly, status} <- [
            {%{@root_a => 0x87}, true, :connected},
            {%{}, false, :connected},
            {%{@root_b => 0x80, @root_c => 0x87}, true, :connected},
            {%{@root_a => 0x80}, true, :connected},
            {@refuse_all, false, :refused},
            {%{@root_c => 0x87}, true, :connected},
            {%{}, false, :connected}
          ] do
        reconnect(broker, suback)
        assert Broker.partly_refused?() === partly, "SUBACK #{inspect(suback)}"
        assert Broker.status() == status
      end
    end
  end

  # --- criterion 2: the change message -------------------------------------------------

  describe "the {:broker_status, status} message (criterion 2)" do
    test "comes for each reconnect with a different partial result" do
      broker = start_with(%{})
      assert Broker.subscribe_status() == :ok

      reconnect(broker, %{@root_a => 0x87})
      assert status_messages() == [:not_connected, :connected]
      assert Broker.partly_refused?() === true

      reconnect(broker, %{})
      assert status_messages() == [:not_connected, :connected]
      assert Broker.partly_refused?() === false
    end

    test "comes after partly_refused?/0 has the new value" do
      broker = start_with(%{})
      assert Broker.subscribe_status() == :ok

      for n <- 1..20 do
        partly = rem(n, 2) == 1
        client = client(broker)
        set_connects({:error, :econnrefused})
        FakeMqttClient.server_disconnect(client, @shutting_down)
        assert_receive {:broker_status, :not_connected}, 2_000
        assert Broker.partly_refused?() === false

        FakeMqttClient.set_suback(if partly, do: %{@root_b => 0x87}, else: %{})
        set_connects(:ok)
        send(broker, :reconnect)
        assert_receive {:broker_status, :connected}, 2_000
        assert Broker.partly_refused?() === partly
      end
    end
  end

  # --- criterion 3 -------------------------------------------------------------------

  describe "the readable state has no detail (criterion 3)" do
    # The rows of the tables of the Broker that other processes can read.
    defp readable_rows(broker) do
      for table <- :ets.all(),
          :ets.info(table, :owner) == broker,
          :ets.info(table, :protection) != :private,
          do: {:ets.info(table, :name), Enum.sort(:ets.tab2list(table))}
    end

    test "it is the same for each partial result, with no name, number or reason code" do
      states =
        for suback <- @partial do
          broker = start_with(suback)
          assert Broker.partly_refused?() === true
          rows = readable_rows(broker)
          text = inspect(rows, limit: :infinity, printable_limit: :infinity)

          for value <- ["root-name", @host, @client_id],
              do: refute(text =~ value, "#{value} is in the readable state")

          :ok = stop_supervised(Broker)
          rows
        end

      assert [_one] = Enum.uniq(states)
    end

    test "the state in a crash report does not name the roots" do
      broker = start_with(%{@root_b => 0x87})
      assert Broker.partly_refused?() === true

      text = inspect(:sys.get_status(broker), limit: :infinity, printable_limit: :infinity)
      for value <- ["root-name", @host, @client_id], do: refute(text =~ value)
    end
  end

  # --- criterion 4 -------------------------------------------------------------------

  describe "partly_refused?/0 never waits for the Broker (criterion 4)" do
    test "with no Broker it is false" do
      assert Process.whereis(Broker) == nil
      assert read_many() == [false]
    end

    test "while the Broker waits for the connect and for the SUBACK it is false" do
      broker = start_broker(@roots, AskingClient)
      assert_receive {:asked, :connect, ^broker}, 2_000
      assert read_many() == [false]

      client = spawn_link(fn -> Process.sleep(:infinity) end)
      send(broker, {:answer, :connect, {:ok, client}})
      assert_receive {:asked, :subscribe, ^broker}, 2_000
      assert read_many() == [false]

      send(broker, {:answer, :subscribe, {:ok, [0, 0x87, 0]}})
      sync(broker)
      assert read_many() == [true]
    end

    test "a Broker that does not run gets no message and causes no delay" do
      broker = start_with(%{@root_a => 0x87})
      :ok = :sys.suspend(broker)

      assert [value] = read_many()
      assert is_boolean(value)
      assert Process.info(broker, :message_queue_len) == {:message_queue_len, 0}
      :ok = :sys.resume(broker)
    end

    test "after a stop and after a kill it is false, also with a new Broker" do
      for {name, stop} <- [stop: &GenServer.stop/1, kill: &Process.exit(&1, :kill)] do
        broker = start_with(%{@root_a => 0x87})
        assert Broker.partly_refused?() === true

        ref = Process.monitor(broker)
        stop.(broker)
        assert_receive {:DOWN, ^ref, :process, ^broker, _reason}, 2_000
        assert read_many() == [false], "after a #{name}"
      end

      new = start_broker(@roots, AskingClient)
      assert_receive {:asked, :connect, ^new}, 2_000
      assert read_many() == [false]
    end
  end

  # --- criterion 5 -------------------------------------------------------------------

  describe "a partly refused subscription counts as connected (criterion 5)" do
    # Runs in the Broker process. The test process has the registered name.
    def send_event(@connection_event, _measurements, %{state: state}, test_pid),
      do: send(test_pid, {:connection_event, state})

    defp connected_metric do
      body = build_conn() |> get("/metrics") |> response(200)
      assert [_line, value] = Regex.run(~r/^#{@connected_metric} (\S+)$/m, body)
      value
    end

    test "the metric is 1, with one :up event and no disconnect" do
      id = "partial-refusal-#{System.unique_integer([:positive])}"
      :ok = :telemetry.attach(id, @connection_event, &__MODULE__.send_event/4, self())
      on_exit(fn -> :telemetry.detach(id) end)

      start_with(%{@root_a => 0x87})
      assert connected_metric() == "1"
      assert_received {:connection_event, :up}
      refute_received {:connection_event, _state}
      refute_received {:fake_mqtt, :disconnect, _client}
    end

    test "the ingest keeps the messages of the accepted roots" do
      broker = start_with(%{@root_a => 0x87})
      FakeMqttClient.publish(client(broker), "root-name-9c2a/x", "value")
      sync(broker)

      assert %Store.Entry{payload: "value", seq: seq} = Store.last("root-name-9c2a/x")
      assert_received {:pushed, "root-name-9c2a/x", ^seq}
    end
  end
end
