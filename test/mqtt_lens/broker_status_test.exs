defmodule MqttLens.BrokerStatusTest do
  @moduledoc """
  Tests of the readable state of `MqttLens.Broker` (ml-y05.35.3.3, criteria 1, 3 and 4).
  `test/mqtt_lens_web/live/topics_live_notice_test.exs` has the tests of the page.

  Spec: features/broker-ingest.md ("Broker connection", "Subscriptions").

  ## Contract (the criteria do not name these, the tests fix them)

    * `MqttLens.Broker.status/0` returns the state of the process with the registered name
      `MqttLens.Broker`, one of three atoms:
        * `:connected`: the connection is up and the broker accepted one root or more.
        * `:refused`: the broker refused all roots at the last subscribe. The state stays while
          the `Broker` tries again, until an attempt has a different result.
        * `:not_connected`: all other states. Also no `Broker` process, a `Broker` that has no
          result of its first attempt yet, and a `Broker` that stopped or was killed.
    * `status/0` never waits for the `Broker` and never sends it a message. It never raises.
    * `MqttLens.Broker.subscribe_status/0` subscribes the caller to the changes and returns
      `:ok`. The caller then gets `{:broker_status, status}`. The message has only the atom.
      A message comes only when the state changed. `status/0` gives the new state before the
      message goes out.

  ## Not fixed by these tests

    * The value of `status/0` for a `Broker` that is busy while its connection is up. Both
      `:connected` (the last known state) and `:not_connected` pass.
    * If the start or the stop of a `Broker` sends a `:not_connected` message.

  Not async: the `Broker` and the control process of the fake client have registered names.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.FakeMqttClient

  @moduletag :capture_log

  @roots ["site/#", "lab/#"]
  @refuse_all %{"site/#" => 0x87, "lab/#" => 0x80}
  # The reason code 0x8B is "server shutting down".
  @shutting_down 0x8B
  @reads 200
  # Much more than 200 reads of a table need, and less than 200 calls with a timeout of 10 ms.
  @reads_ms 2_000

  defmodule NullStore do
    @moduledoc false
    def put(_message), do: {:ok, 1}
  end

  defmodule NullDispatcher do
    @moduledoc false
    def push(_topic, _seq), do: :ok
  end

  defmodule AskingClient do
    @moduledoc false
    # Each call blocks the Broker until the test gives the answer.
    @behaviour MqttLens.Broker.Client

    @test_process MqttLens.BrokerStatusTest.TestProcess
    def test_process, do: @test_process

    @impl true
    def connect(_opts), do: ask(:connect)

    @impl true
    def subscribe(_client, _topics), do: ask(:subscribe)

    @impl true
    def disconnect(_client), do: :ok

    defp ask(call) do
      send(@test_process, {:asked, call, self()})

      receive do
        {:answer, ^call, answer} -> answer
      end
    end
  end

  setup do
    start_supervised!({FakeMqttClient, test_pid: self()})
    :ok
  end

  # --- helpers -----------------------------------------------------------------------

  defp start_broker(opts \\ []) do
    args =
      Keyword.merge(
        [
          broker: %{
            host: "broker.example.org",
            port: 1883,
            tls: false,
            ca_file: nil,
            anonymous: true,
            username: nil,
            password: nil,
            protocol_version: "5.0",
            client_id: "lens-status-test",
            subscribe_roots: @roots
          },
          limits: Limits.load!(%{}),
          store: NullStore,
          dispatcher: NullDispatcher,
          client: FakeMqttClient
        ],
        opts
      )

    # A Broker that waits for an answer of the AskingClient does not stop on a shutdown.
    start_supervised!(
      Supervisor.child_spec({Broker, args}, restart: :temporary, shutdown: :brutal_kill)
    )
  end

  defp start_asking_broker do
    Process.register(self(), AskingClient.test_process())
    start_broker(client: AskingClient)
  end

  # A :sys call is handled after all messages that are already in the mailbox.
  defp sync(broker), do: _ = :sys.get_state(broker, 30_000)

  # The client of the next subscribe, after the Broker handled the result.
  defp await_client(broker) do
    assert_receive {:fake_mqtt, :subscribe, client, _topics}, 2_000
    sync(broker)
    client
  end

  # The results of all connects from now on.
  defp set_connects(result) do
    results = if result == :ok, do: [], else: List.duplicate(result, 10_000)
    Agent.update(FakeMqttClient.Control, &%{&1 | connect_results: results})
  end

  # The client process stops, and the Broker handled this.
  defp stop_client(broker, client, fun) do
    ref = Process.monitor(client)
    fun.()
    assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 2_000
    sync(broker)
  end

  defp lose_connection(broker, client) do
    set_connects({:error, :econnrefused})

    stop_client(broker, client, fn -> FakeMqttClient.server_disconnect(client, @shutting_down) end)
  end

  # The next attempt now, and not at the end of the backoff. The message is the one of the
  # reconnect timer. The timer itself has no effect on a connection that is up.
  defp try_again(broker) do
    send(broker, :reconnect)
    sync(broker)
  end

  defp accept_all(broker) do
    FakeMqttClient.set_suback(%{})
    set_connects(:ok)
    try_again(broker)
  end

  # The different results of many reads.
  defp read_many do
    task = Task.async(fn -> for _ <- 1..@reads, uniq: true, do: Broker.status() end)

    case Task.yield(task, @reads_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, statuses} -> statuses
      nil -> flunk("#{@reads} reads of the state took more than #{@reads_ms} ms")
    end
  end

  defp queue_len(pid) do
    {:message_queue_len, n} = Process.info(pid, :message_queue_len)
    n
  end

  # All status messages in the mailbox, oldest first.
  defp status_messages do
    receive do
      {:broker_status, status} -> [status | status_messages()]
    after
      0 -> []
    end
  end

  defp subscribe_status, do: assert(Broker.subscribe_status() == :ok)

  # --- the states --------------------------------------------------------------------

  describe "status/0" do
    test "is :connected after a connect and a subscribe that succeed" do
      broker = start_broker()
      await_client(broker)
      assert Broker.status() == :connected
    end

    test "is :not_connected when the connect fails, for each reason" do
      for reason <- [
            :econnrefused,
            :nxdomain,
            :timeout,
            {:tls_alert, {:unknown_ca, ~c"text"}},
            {:unauthorized_client, %{}}
          ] do
        set_connects({:error, reason})
        broker = start_broker()
        assert_receive {:fake_mqtt, :connect, nil, _opts}, 2_000
        sync(broker)
        assert Broker.status() == :not_connected, "reason #{inspect(reason)}"
        :ok = stop_supervised(Broker)
      end
    end

    test "follows a lost connection and a new connection" do
      broker = start_broker()
      client = await_client(broker)

      lose_connection(broker, client)
      assert Broker.status() == :not_connected
      try_again(broker)
      assert Broker.status() == :not_connected

      accept_all(broker)
      assert Broker.status() == :connected
    end

    test "is :not_connected after the client process stopped" do
      broker = start_broker()
      client = await_client(broker)
      set_connects({:error, :econnrefused})
      stop_client(broker, client, fn -> FakeMqttClient.exit_client(client, :tcp_closed) end)
      assert Broker.status() == :not_connected
    end

    test "is :refused when the broker refuses all roots, also while the Broker tries again" do
      FakeMqttClient.set_suback(@refuse_all)
      broker = start_broker()
      await_client(broker)
      assert Broker.status() == :refused

      for _ <- 1..5 do
        try_again(broker)
        assert Broker.status() == :refused
      end

      accept_all(broker)
      assert Broker.status() == :connected
    end

    test "is :refused when a new connection is refused after a good one" do
      broker = start_broker()
      client = await_client(broker)
      assert Broker.status() == :connected

      lose_connection(broker, client)
      FakeMqttClient.set_suback(@refuse_all)
      set_connects(:ok)
      try_again(broker)
      assert Broker.status() == :refused
    end

    test "is :not_connected when the connect fails after a refused subscription" do
      FakeMqttClient.set_suback(@refuse_all)
      broker = start_broker()
      await_client(broker)
      assert Broker.status() == :refused

      set_connects({:error, :econnrefused})
      try_again(broker)
      assert Broker.status() == :not_connected
    end

    test "is :connected when the broker refuses only one of the roots" do
      FakeMqttClient.set_suback(%{"lab/#" => 0x87})
      broker = start_broker()
      await_client(broker)
      assert Broker.status() == :connected
    end
  end

  # --- criterion 4 -------------------------------------------------------------------

  describe "status/0 never waits for the Broker (criterion 4)" do
    test "with no Broker it is :not_connected" do
      assert Process.whereis(Broker) == nil
      assert read_many() == [:not_connected]
    end

    test "while the Broker waits for the connect and for the SUBACK it is :not_connected" do
      broker = start_asking_broker()
      assert_receive {:asked, :connect, ^broker}, 2_000
      assert read_many() == [:not_connected]

      client = spawn_link(fn -> Process.sleep(:infinity) end)
      send(broker, {:answer, :connect, {:ok, client}})
      assert_receive {:asked, :subscribe, ^broker}, 2_000
      assert read_many() == [:not_connected]

      send(broker, {:answer, :subscribe, {:ok, [0, 0]}})
      sync(broker)
      assert Broker.status() == :connected
    end

    test "a Broker that does not run gets no message and causes no delay" do
      broker = start_broker()
      await_client(broker)
      :ok = :sys.suspend(broker)

      assert [status] = read_many()
      assert status in [:connected, :not_connected]
      assert queue_len(broker) == 0
      :ok = :sys.resume(broker)
    end

    test "after a stop and after a kill it is :not_connected" do
      for {name, stop} <- [stop: &GenServer.stop/1, kill: &Process.exit(&1, :kill)] do
        broker = start_broker()
        await_client(broker)
        assert Broker.status() == :connected

        ref = Process.monitor(broker)
        stop.(broker)
        assert_receive {:DOWN, ^ref, :process, ^broker, _reason}, 2_000
        assert read_many() == [:not_connected], "after a #{name}"
      end
    end

    test "a new Broker does not start with the state of the one before it" do
      broker = start_broker()
      await_client(broker)
      assert Broker.status() == :connected

      ref = Process.monitor(broker)
      Process.exit(broker, :kill)
      assert_receive {:DOWN, ^ref, :process, ^broker, :killed}, 2_000

      new = start_asking_broker()
      assert_receive {:asked, :connect, ^new}, 2_000
      assert read_many() == [:not_connected]
    end
  end

  # --- the change event --------------------------------------------------------------

  describe "subscribe_status/0" do
    test "gives one message with only the state for each change" do
      subscribe_status()
      broker = start_broker()
      client = await_client(broker)
      # A message for the start is permitted.
      assert status_messages() in [[:connected], [:not_connected, :connected]]

      lose_connection(broker, client)
      assert status_messages() == [:not_connected]

      FakeMqttClient.set_suback(@refuse_all)
      set_connects(:ok)
      try_again(broker)
      assert status_messages() == [:refused]

      accept_all(broker)
      assert status_messages() == [:connected]
    end

    test "gives no message when an attempt has the same result" do
      FakeMqttClient.set_suback(@refuse_all)
      broker = start_broker()
      await_client(broker)
      subscribe_status()

      for _ <- 1..5, do: try_again(broker)
      assert status_messages() == []

      set_connects({:error, :econnrefused})
      for _ <- 1..5, do: try_again(broker)
      assert status_messages() == [:not_connected]
    end

    test "status/0 has the new state when the message comes" do
      broker = start_broker()
      client = await_client(broker)
      subscribe_status()

      for _ <- 1..20, reduce: client do
        client ->
          set_connects({:error, :econnrefused})
          FakeMqttClient.server_disconnect(client, @shutting_down)
          assert_receive {:broker_status, :not_connected}, 2_000
          assert Broker.status() == :not_connected

          flush_client_messages()
          set_connects(:ok)
          send(broker, :reconnect)
          assert_receive {:broker_status, :connected}, 2_000
          assert Broker.status() == :connected
          await_client(broker)
      end
    end
  end

  defp flush_client_messages do
    receive do
      message when elem(message, 0) == :fake_mqtt -> flush_client_messages()
    after
      0 -> :ok
    end
  end
end
