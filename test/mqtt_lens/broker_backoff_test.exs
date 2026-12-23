defmodule MqttLens.BrokerBackoffTest do
  @moduledoc """
  Tests of the reconnect backoff of `MqttLens.Broker` for a connection that fails soon after
  connect and subscribe (ml-y05.33, criteria 1-5).

  Contract under test (the criteria do not name these, the tests fix them):

    * The Broker draws each reconnect delay as `Broker.backoff/1` does: one call
      `:rand.uniform(limit + 1)`, minus 1, with
      `limit = min(60_000, 1_000 * 2 ** retry_count)`. It uses `:rand.uniform/1` for nothing
      else. It then starts one timer with that delay.
    * After each connect and subscribe that succeed, the Broker starts one stable timer of
      60 000 ms with a message to itself. Only that message sets the retry count to 0.
    * The timers are `:erlang.send_after` or `:erlang.start_timer` timers
      (`Process.send_after/3` is one).
    * The stable message identifies its connection (for example with a unique reference). A
      message of an old connection can be in the mailbox already, thus a cancel of the timer
      alone is not sufficient.

  No test waits for a real backoff or for the 60 s. A trace session shows the draws and the
  timers of the real Broker code, with no test option in the Broker. The test cancels a
  reconnect timer and sends its message immediately. It also sends the message of the stable
  timer itself, as the timer does after 60 s.

  The tests look at the delay limit (the argument of the draw), not at the random delay. Thus
  no result depends on a random number.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.FakeMqttClient

  @moduletag :capture_log

  @stable_ms 60_000
  @ten_minutes_ms 600_000

  # The reason code 0x8E is "session taken over" (the client_id takeover).
  @taken_over 0x8E

  setup do
    start_supervised!({FakeMqttClient, test_pid: self()})

    session = :trace.session_create(:broker_backoff_test, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)

    {:module, :rand} = Code.ensure_loaded(:rand)

    for mfa <- [
          {:rand, :uniform, 1},
          {:erlang, :send_after, 3},
          {:erlang, :send_after, 4},
          {:erlang, :start_timer, 3},
          {:erlang, :start_timer, 4}
        ] do
      1 = :trace.function(session, mfa, [{:_, [], [{:return_trace}]}], [:global])
    end

    %{session: session}
  end

  # --- helpers -----------------------------------------------------------------------

  defp start_broker(session) do
    args = [
      broker: %{
        host: "broker.example.org",
        port: 1883,
        tls: false,
        ca_file: nil,
        anonymous: true,
        username: nil,
        password: nil,
        protocol_version: "5.0",
        client_id: "lens-backoff-test",
        subscribe_roots: ["#"]
      },
      limits: Limits.load!(%{"limits" => %{}}),
      store: __MODULE__.NullStore,
      dispatcher: __MODULE__.NullDispatcher,
      client: FakeMqttClient,
      name: __MODULE__.Broker
    ]

    # The Broker connects immediately after init/1, so the trace must be on before the start.
    :trace.process(session, :new_processes, true, [:call])
    broker = start_supervised!(Supervisor.child_spec({Broker, args}, restart: :temporary))
    :trace.process(session, :new_processes, false, [:call])
    broker
  end

  # Wait for the next connect and subscribe, until the Broker has handled the SUBACK.
  defp await_up(broker) do
    assert_receive {:fake_mqtt, :connect, client, _opts} when is_pid(client), 2_000
    assert_receive {:fake_mqtt, :subscribe, ^client, _topics}, 2_000
    sync(broker)
    client
  end

  # A :sys call is handled after all messages that are already in the mailbox.
  defp sync(broker), do: _ = :sys.get_state(broker)

  # The next traced call of the Broker, in the sequence of the calls:
  # {:draw, limit_ms, delay_ms} or {:timer, ms, timer_ref, message}.
  defp next_call(broker, timeout) do
    receive do
      {:trace, ^broker, :call, {module, name, args}} ->
        arity = length(args)
        assert_receive {:trace, ^broker, :return_from, {^module, ^name, ^arity}, result}, 2_000
        traced(name, args, result)
    after
      timeout -> nil
    end
  end

  defp traced(:uniform, [n], drawn), do: {:draw, n - 1, drawn - 1}
  defp traced(:send_after, [ms, _to, msg | _], timer), do: {:timer, ms, timer, msg}
  defp traced(:start_timer, [ms, _to, msg | _], t), do: {:timer, ms, t, {:timeout, t, msg}}

  # Wait until the Broker has drawn the next reconnect delay and has started its timer. Then
  # make the timer fire now. Returns {limit, stable}: the limit of the delay in ms, and the
  # number of the stable timers that the Broker started before the draw.
  defp next_retry(broker, stable \\ 0) do
    case next_call(broker, 2_000) do
      {:draw, limit, delay} ->
        fire_reconnect(broker, delay)
        {limit, stable}

      {:timer, @stable_ms, _timer, _message} ->
        next_retry(broker, stable + 1)

      # Not a timer of the Broker code: a library call with a timeout (for example the logger).
      {:timer, _ms, _timer, _message} ->
        next_retry(broker, stable)

      nil ->
        flunk("the Broker did not draw a reconnect delay")
    end
  end

  defp fire_reconnect(broker, delay) do
    case next_call(broker, 2_000) do
      {:timer, ^delay, timer, message} ->
        # `false`: the timer fired already.
        if :erlang.cancel_timer(timer), do: send(broker, message)

      {:timer, _ms, _timer, _message} ->
        fire_reconnect(broker, delay)

      other ->
        flunk("no reconnect timer with the drawn delay of #{delay} ms, got: #{inspect(other)}")
    end
  end

  defp next_limit(broker), do: broker |> next_retry() |> elem(0)

  # The server closes the connection. Returns the limit of the reconnect delay.
  defp drop_connection(client, broker) do
    :ok = FakeMqttClient.server_disconnect(client, @taken_over)
    next_limit(broker)
  end

  # `count` times: connect, subscribe, then the server closes. Returns the delay limits.
  defp short_connections(broker, count) do
    for _ <- 1..count, do: broker |> await_up() |> drop_connection(broker)
  end

  # The messages of the stable timers that the Broker started since the last look. Use it only
  # while a connection is up.
  defp stable_messages(session, broker) do
    sync(broker)
    ref = :trace.delivered(session, broker)
    assert_receive {:trace_delivered, ^broker, ^ref}, 2_000

    calls = fn -> next_call(broker, 0) end |> Stream.repeatedly() |> Enum.take_while(& &1)
    for {:timer, @stable_ms, _timer, message} <- calls, do: message
  end

  # The message of the stable timer of the connection that is up now.
  defp stable_message(session, broker) do
    case stable_messages(session, broker) do
      [message] ->
        message

      messages ->
        flunk(
          "expected one timer of #{@stable_ms} ms after connect and subscribe, " <>
            "got #{length(messages)}"
        )
    end
  end

  # --- criteria 1 and 2: short connections -------------------------------------------

  describe "criteria 1 and 2: a connection that fails soon after connect and subscribe" do
    test "the delay limit grows 1, 2, 4 ... to 60 s and stays there", %{session: session} do
      broker = start_broker(session)

      assert short_connections(broker, 9) ==
               [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]
    end

    test "the limit grows also when the client exits (MQTT 3.1.1, frame_too_large)",
         %{session: session} do
      broker = start_broker(session)

      limits =
        for _ <- 1..4 do
          client = await_up(broker)
          reason = {:shutdown, {:frame_parse_error, :frame_too_large}}
          :ok = FakeMqttClient.exit_client(client, reason)
          next_limit(broker)
        end

      assert limits == [1_000, 2_000, 4_000, 8_000]
    end

    test "failed connects, refused subscribes and short connections use one retry count",
         %{session: session} do
      FakeMqttClient.push_connect_results([{:error, :econnrefused}])
      broker = start_broker(session)
      assert_receive {:fake_mqtt, :connect, nil, _}, 2_000
      assert next_limit(broker) == 1_000

      # The next connection is up for a short time. The one after it gets a refused subscribe.
      client = await_up(broker)
      FakeMqttClient.set_suback(%{"#" => 0x87})
      assert drop_connection(client, broker) == 2_000
      assert_receive {:fake_mqtt, :disconnect, _client}, 2_000
      assert next_limit(broker) == 4_000
    end
  end

  # --- criteria 1 and 3: stable connections ------------------------------------------

  describe "criteria 1 and 3: a connection that stays up for 60 s" do
    test "starts one timer of 60 s after each connect and subscribe that succeed",
         %{session: session} do
      broker = start_broker(session)

      for _ <- 1..3 do
        client = await_up(broker)
        assert stable_message(session, broker)
        drop_connection(client, broker)
      end
    end

    test "a failed connect and a refused subscribe start no timer of 60 s", %{session: session} do
      FakeMqttClient.set_suback(%{"#" => 0x87})
      FakeMqttClient.push_connect_results([{:error, :econnrefused}])
      broker = start_broker(session)

      # {delay limit, number of stable timers}
      assert next_retry(broker) == {1_000, 0}
      assert next_retry(broker) == {2_000, 0}
      assert next_retry(broker) == {4_000, 0}
    end

    test "sets the retry count to 0: the next delay is 0 to 1 s again", %{session: session} do
      broker = start_broker(session)
      assert short_connections(broker, 4) == [1_000, 2_000, 4_000, 8_000]

      client = await_up(broker)
      message = stable_message(session, broker)
      :ok = FakeMqttClient.publish(client, "plant/line-1", "21.5")
      sync(broker)
      assert stable_messages(session, broker) == [], "a PUBLISH started the 60 s again"

      send(broker, message)
      sync(broker)
      refute_received {:fake_mqtt, :disconnect, _}

      assert drop_connection(client, broker) == 1_000
      # And the growth starts again from there.
      assert short_connections(broker, 2) == [2_000, 4_000]
    end
  end

  # --- criterion 4: the timer of an old connection -----------------------------------

  describe "criterion 4: the stable timer of an old connection" do
    test "has no effect on a new connection", %{session: session} do
      broker = start_broker(session)

      client_a = await_up(broker)
      message_a = stable_message(session, broker)
      assert drop_connection(client_a, broker) == 1_000

      client_b = await_up(broker)
      message_b = stable_message(session, broker)
      send(broker, message_a)
      sync(broker)
      assert drop_connection(client_b, broker) == 2_000

      # The timer of the current connection has its effect, also after an old message.
      client_c = await_up(broker)
      message_c = stable_message(session, broker)
      send(broker, message_b)
      send(broker, message_c)
      sync(broker)
      assert drop_connection(client_c, broker) == 1_000
    end

    test "has no effect when it fires directly after the connection is lost",
         %{session: session} do
      broker = start_broker(session)
      client_a = await_up(broker)
      message_a = stable_message(session, broker)

      # The mailbox has the disconnect first, then the message of the timer.
      :sys.suspend(broker)
      ref = Process.monitor(client_a)
      :ok = FakeMqttClient.server_disconnect(client_a, @taken_over)
      assert_receive {:DOWN, ^ref, :process, ^client_a, _reason}, 2_000
      send(broker, message_a)
      :sys.resume(broker)
      assert next_limit(broker) == 1_000

      client_b = await_up(broker)
      assert drop_connection(client_b, broker) == 2_000
    end
  end

  # --- criterion 5: load on the broker -----------------------------------------------

  # Counts the connect and subscribe cycles that start in the first 10 minutes when the server
  # closes each connection immediately. The clock is virtual: it adds `share` of each delay
  # limit. A connection time of 0 ms is the worst case, a longer one gives fewer cycles.
  # It stops at `max + 1` cycles, so a loop with no growth ends too.
  defp cycles_in_ten_minutes(broker, share, max) do
    Enum.reduce_while(Stream.iterate(1, &(&1 + 1)), 0, fn cycle, clock ->
      clock = clock + share * (broker |> await_up() |> drop_connection(broker))

      if clock > @ten_minutes_ms or cycle > max,
        do: {:halt, cycle},
        else: {:cont, clock}
    end)
  end

  describe "criterion 5: connect and subscribe cycles in the first 10 minutes" do
    # Full jitter can draw a short delay by chance, so a count with real random numbers has no
    # fixed upper limit. These counts use a fixed share of each delay limit.

    # 15 = the first connect, 6 retries with the limits 1, 2, 4, 8, 16 and 32 s (sum 63 s), and
    # floor((600 - 63) / 60) = 8 retries with the limit 60 s.
    test "at most 15 when each delay is its upper limit", %{session: session} do
      assert session |> start_broker() |> cycles_in_ten_minutes(1, 15) <= 15
    end

    # 25 = the first connect, 6 retries with a sum of 31.5 s, and
    # floor((600 - 31.5) / 30) = 18 retries of 30 s. Without growth it is about 1 200.
    test "at most 25 when each delay is the mean of the full jitter", %{session: session} do
      assert session |> start_broker() |> cycles_in_ten_minutes(0.5, 25) <= 25
    end
  end
end

defmodule MqttLens.BrokerBackoffTest.NullStore do
  @moduledoc false
  def put(_msg), do: {:ok, 1}
end

defmodule MqttLens.BrokerBackoffTest.NullDispatcher do
  @moduledoc false
  def push(_topic, _seq), do: :ok
end
