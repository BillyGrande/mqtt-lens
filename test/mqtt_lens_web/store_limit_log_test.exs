defmodule MqttLensWeb.StoreLimitLogTest do
  @moduledoc """
  The log event `store_limit` (ml-y05.35.3.2, criteria 4, 5 and 6).

  Specs: architecture/resource-safety.md ("Store limits", "Telemetry events"),
  architecture/observability.md (log events; no topic and no payload in the log).

  ## Contract

    * Each event `[:mqtt_lens, :ingest, :dropped]` counts for the log, with each reason of
      architecture/resource-safety.md, "Telemetry events".
    * The text is exactly `store_limit reason=<reason> dropped=<number>`, at level warning. The
      metadata has `event: :store_limit`, `reason` (the atom) and `dropped` (the number). The
      console format does not print the metadata, so the text has the values too.
    * The first drop of a reason gives a line at once. Then a drop gives a line only when 60 000 ms
      or more went by since the last line of this reason. `dropped` is the sum of `count` of all
      drops since the last line of this reason, with the drop that gives the line. Thus no drop
      is lost and none counts two times, also with drops from many processes at the same time.
    * An unknown reason is not external text in the log: it gives the reason `other`, or no line.
    * The clock is a function that gives the time in ms, read at run time:
      `config :mqtt_lens, MqttLensWeb.Telemetry.DropLog, clock: fun`. The default is the
      monotonic time of the VM, which can be negative.
    * The state is below the supervisor `MqttLensWeb.Telemetry`: a stop and a start of this
      supervisor gives a new state.
    * An error (for example in the clock) does not stop the log for ever, and does not change
      the metrics.

  Not async: the tests restart `MqttLensWeb.Telemetry`, use the registered names of the ingest
  processes and read all log events.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.Dispatcher
  alias MqttLens.FakeMqttClient
  alias MqttLens.Store
  alias MqttLensWeb.StoreFixtures
  alias MqttLensWeb.Telemetry.DropLog

  @endpoint MqttLensWeb.OpsEndpoint

  @moduletag :capture_log

  @dropped_event [:mqtt_lens, :ingest, :dropped]
  @reasons [
    :queue_full,
    :topic_too_long,
    :topic_invalid,
    :max_topics,
    :store_timeout,
    :store_down
  ]
  @minute 60_000

  setup do
    clock = :atomics.new(1, signed: true)
    old = Application.fetch_env(:mqtt_lens, DropLog)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:mqtt_lens, DropLog, value)
        :error -> Application.delete_env(:mqtt_lens, DropLog)
      end

      restart_telemetry(fn -> :ok end)
    end)

    set_clock(fn -> :atomics.get(clock, 1) end)
    restart_telemetry(fn -> :ok end)

    id = :mqtt_lens_store_limit_test_probe
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)

    %{clock: clock}
  end

  # --- criterion 4 ------------------------------------------------------------------------

  describe "the line (criterion 4)" do
    for reason <- @reasons do
      @reason reason
      test "the first drop with the reason #{reason} gives one line at level warning" do
        drop(@reason)

        event = next_event()
        assert event.level == :warning
        assert text(event) == "store_limit reason=#{@reason} dropped=1"
        assert %{event: :store_limit, reason: @reason, dropped: 1} = event.meta
        assert lines() == []
      end
    end

    test "it has the sum of the counts" do
      drop(:queue_full, 25)
      assert next_line() == {:queue_full, 25}
    end
  end

  describe "one line per minute for each reason (criterion 4)" do
    test "the next line comes after a minute and has all drops since the last line", %{
      clock: clock
    } do
      drop(:max_topics)
      for _ <- 1..500, do: drop(:max_topics)
      set_time(clock, @minute - 1)
      for _ <- 1..500, do: drop(:max_topics)
      set_time(clock, @minute)
      drop(:max_topics)

      assert next_line() == {:max_topics, 1}
      # No other line came between: this one has all drops.
      assert next_line() == {:max_topics, 1_001}

      # The minute starts again at the last line, and the number too.
      set_time(clock, 2 * @minute - 1)
      drop(:max_topics, 3)
      set_time(clock, 2 * @minute)
      drop(:max_topics, 4)
      assert next_line() == {:max_topics, 7}

      # A long time with no drop gives no more than one line.
      set_time(clock, 100 * @minute)
      drop(:max_topics)
      drop(:max_topics)
      assert next_line() == {:max_topics, 1}
      assert lines() == []
    end

    test "each reason has its own minute and its own number", %{clock: clock} do
      drop(:queue_full)
      assert next_line() == {:queue_full, 1}

      set_time(clock, 30_000)
      for reason <- @reasons, do: drop(reason, 2)
      expected = for reason <- @reasons -- [:queue_full], do: {reason, 2}
      assert Enum.sort(for _ <- expected, do: next_line()) == Enum.sort(expected)

      set_time(clock, @minute)
      for reason <- @reasons, do: drop(reason, 5)
      assert next_line() == {:queue_full, 7}
      assert lines() == []

      set_time(clock, 30_000 + @minute)
      for reason <- @reasons, do: drop(reason, 1)
      expected = for reason <- @reasons -- [:queue_full], do: {reason, 6}
      assert Enum.sort(for _ <- expected, do: next_line()) == Enum.sort(expected)
      assert lines() == []
    end

    test "a negative time is correct too", %{clock: clock} do
      start = -5_000_000_000
      set_time(clock, start)
      restart_telemetry(fn -> :ok end)

      drop(:max_topics)
      drop(:max_topics)
      set_time(clock, start + @minute)
      drop(:max_topics)

      assert next_line() == {:max_topics, 1}
      assert next_line() == {:max_topics, 2}
      assert lines() == []
    end

    test "with the default clock many drops give one line" do
      Application.delete_env(:mqtt_lens, DropLog)
      restart_telemetry(fn -> :ok end)

      for _ <- 1..1_000, do: drop(:max_topics)

      assert next_line() == {:max_topics, 1}
      assert lines() == []
    end

    test "drops from many processes give one line, and no drop is lost", %{clock: clock} do
      drop_from_many_processes(20, 500)
      assert {:max_topics, first} = next_line()
      assert lines() == []

      set_time(clock, @minute)
      drop_from_many_processes(20, 500)
      assert {:max_topics, second} = next_line()
      assert lines() == []

      set_time(clock, 2 * @minute)
      drop(:max_topics)
      assert {:max_topics, third} = next_line()
      assert first + second + third == 20_001
    end
  end

  describe "no external value (criterion 4)" do
    test "an unknown reason is not in the log and does not give a line for each value" do
      for n <- 1..500 do
        :telemetry.execute(@dropped_event, %{count: 1}, %{reason: "outside/#{n}"})
        :telemetry.execute(@dropped_event, %{count: 1}, %{reason: {:outside, n}})
      end

      # A known reason after them, so that all events were handled.
      drop(:max_topics)

      events = events_until({:max_topics, 1})
      refute dump(events) =~ "outside"
      assert length(events) <= 2
      for event <- events, do: assert(event.meta.reason in [:other, :max_topics])
    end

    test "the other metadata of an event is not in the log" do
      :telemetry.execute(@dropped_event, %{count: 1}, %{
        reason: :max_topics,
        topic: "outside/topic",
        payload: "outside-payload"
      })

      event = next_event()
      assert text(event) == "store_limit reason=max_topics dropped=1"
      refute dump([event]) =~ "outside"
    end
  end

  # --- criterion 5 ------------------------------------------------------------------------

  describe "the real ingest (criterion 5)" do
    test "a drop at max_topics of the real Store gives a line with no topic", %{clock: clock} do
      StoreFixtures.start_test_store(StoreFixtures.small_store_opts())
      for n <- 1..10, do: StoreFixtures.put_message!("known/#{n}", "x")
      assert lines() == []

      for n <- 1..40, do: assert(put("secret-topic/#{n}") == {:dropped, :max_topics})
      set_time(clock, @minute)
      assert put("secret-topic/41") == {:dropped, :max_topics}

      events = [next_event(), next_event()]
      assert Enum.map(events, &line/1) == [{:max_topics, 1}, {:max_topics, 40}]
      refute dump(events) =~ "secret"
      wait_until(fn -> dropped_metric("max_topics") >= 41 end)
      assert lines() == []
    end

    test "the drops of the real Broker give one line for each reason with no topic" do
      start_supervised!({FakeMqttClient, test_pid: self()})
      StoreFixtures.start_test_store(StoreFixtures.small_store_opts())
      start_supervised!({Dispatcher, batch_max: 500, batch_interval_ms: 50})
      client = start_broker()

      FakeMqttClient.publish_many(client, 30, fn n -> {"secret-topic/#{n}", "secret-pay"} end)

      FakeMqttClient.publish_many(client, 5, fn n ->
        {String.duplicate("secret-topic", 100) <> "#{n}", "secret-pay"}
      end)

      FakeMqttClient.publish_many(client, 5, fn n -> {"secret-topic/#{n}/#", "secret-pay"} end)

      events = for _ <- 1..3, do: next_event()

      assert Enum.sort(Enum.map(events, &line/1)) ==
               [max_topics: 1, topic_invalid: 1, topic_too_long: 1]

      refute dump(events) =~ "secret"
      assert lines() == []
    end
  end

  # --- criterion 6 ------------------------------------------------------------------------

  describe "errors and restarts (criterion 6)" do
    test "an error in the clock does not stop the log for ever or change the metrics", %{
      clock: clock
    } do
      before = dropped_metric("max_topics")

      for wrong <- [
            fn -> raise "clock" end,
            fn -> exit(:clock) end,
            fn -> throw(:clock) end
          ] do
        set_clock(wrong)
        drop(:max_topics)
      end

      set_time(clock, 10 * @minute)
      set_clock(fn -> :atomics.get(clock, 1) end)
      flush_events()

      assert_logs_again(clock)
      wait_until(fn -> dropped_metric("max_topics") >= before + 4 end)
    end

    test "a wrong event does not stop the log", %{clock: clock} do
      for measurements <- [%{}, %{count: nil}, %{count: "x"}, %{count: -1}, %{count: 1.5}],
          metadata <- [%{}, %{reason: nil}, %{reason: %{}}, %{reason: :max_topics}] do
        :telemetry.execute(@dropped_event, measurements, metadata)
      end

      assert_logs_again(clock)
    end

    test "drops while the telemetry supervisor is stopped do not stop the log", %{clock: clock} do
      restart_telemetry(fn -> for _ <- 1..3, do: drop(:max_topics) end)

      assert_logs_again(clock)
    end

    test "drops while a child is stopped, and a kill of a child, do not stop the log", %{
      clock: clock
    } do
      for {id, _pid} <- children() do
        :ok = Supervisor.terminate_child(MqttLensWeb.Telemetry, id)
        for _ <- 1..3, do: drop(:max_topics)
        {:ok, pid} = Supervisor.restart_child(MqttLensWeb.Telemetry, id)
        assert_logs_again(clock)

        Process.exit(pid, :kill)
        wait_until(fn -> Enum.any?(children(), &(elem(&1, 0) == id and elem(&1, 1) != pid)) end)
        assert_logs_again(clock)
      end
    end
  end

  # --- drops ------------------------------------------------------------------------------

  defp drop(reason, count \\ 1),
    do: :telemetry.execute(@dropped_event, %{count: count}, %{reason: reason})

  defp drop_from_many_processes(processes, drops) do
    1..processes
    |> Enum.map(fn _ -> Task.async(fn -> drop_times(drops) end) end)
    |> Task.await_many(30_000)
  end

  defp drop_times(drops), do: for(_ <- 1..drops, do: drop(:max_topics))

  # After the time of each line before, a drop gives a line again. The first drops can come
  # before the handler.
  defp assert_logs_again(clock) do
    flush_events()

    wait_until(fn ->
      set_time(clock, :atomics.get(clock, 1) + 2 * @minute)
      drop(:max_topics)
      Enum.any?(flush_events(), &(text(&1) =~ ~r/\Astore_limit reason=max_topics dropped=\d+\z/))
    end)

    flush_events()
  end

  defp put(topic), do: Store.put(%{topic: topic, payload: "secret-pay", retain: false, qos: 0})

  defp start_broker do
    config = %{
      host: "secret-host.example.org",
      port: 1883,
      tls: false,
      ca_file: nil,
      anonymous: true,
      username: nil,
      password: nil,
      protocol_version: "5.0",
      client_id: "store-limit-test",
      subscribe_roots: ["#"]
    }

    opts = [
      broker: config,
      limits: Limits.load!(%{}),
      store: Store,
      dispatcher: Dispatcher,
      client: FakeMqttClient
    ]

    start_supervised!(Supervisor.child_spec({Broker, opts}, restart: :temporary))
    assert_receive {:fake_mqtt, :subscribe, client, _topics}, 5_000
    client
  end

  # --- clock and processes ------------------------------------------------------------------

  defp set_clock(fun), do: Application.put_env(:mqtt_lens, DropLog, clock: fun)

  defp set_time(clock, ms), do: :atomics.put(clock, 1, ms)

  # Runs `fun` while the telemetry supervisor of the application is stopped.
  defp restart_telemetry(fun) do
    :ok = Supervisor.terminate_child(MqttLens.Supervisor, MqttLensWeb.Telemetry)

    try do
      fun.()
    after
      {:ok, _pid} = Supervisor.restart_child(MqttLens.Supervisor, MqttLensWeb.Telemetry)
    end
  end

  defp children do
    for {id, pid, _type, _modules} <- Supervisor.which_children(MqttLensWeb.Telemetry),
        is_pid(pid),
        do: {id, pid}
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  # --- log ----------------------------------------------------------------------------------

  # The next store_limit event. Fails when none comes.
  defp next_event do
    assert_receive {:log_probe, event}, 2_000, "no store_limit line in the log"
    event
  end

  defp next_line, do: line(next_event())

  # The reason and the number of an event. The text and the metadata must agree.
  defp line(event) do
    %{reason: reason, dropped: dropped} = event.meta
    assert event.level == :warning
    assert text(event) == "store_limit reason=#{reason} dropped=#{dropped}"
    {reason, dropped}
  end

  # The store_limit lines that are left. The short wait is for a line of another process.
  defp lines do
    receive do
      {:log_probe, event} -> [line(event) | lines()]
    after
      50 -> []
    end
  end

  defp events_until(line, events \\ []) do
    event = next_event()
    events = events ++ [event]
    if line(event) == line, do: events, else: events_until(line, events)
  end

  defp flush_events do
    receive do
      {:log_probe, event} -> [event | flush_events()]
    after
      0 -> []
    end
  end

  defp text(event), do: __MODULE__.LogProbe.text(event)

  defp dump(events), do: inspect(events, limit: :infinity, printable_limit: :infinity)

  defp dropped_metric(reason) do
    body = get(build_conn(), "/metrics").resp_body
    pattern = ~r/^mqtt_lens_ingest_dropped_messages_total\{reason="#{reason}"\} (\d+)$/m

    case Regex.run(pattern, body) do
      [_, number] -> String.to_integer(number)
      nil -> 0
    end
  end
end

defmodule MqttLensWeb.StoreLimitLogTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each store_limit event to the test process.
  # The word boundary leaves out the file name of this test in a stack trace.

  def log(event, %{config: %{pid: pid}}) do
    if Map.get(event.meta, :event) == :store_limit or text(event) =~ ~r/\bstore_limit\b/,
      do: send(pid, {:log_probe, event})
  end

  def text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  def text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  def text(%{msg: {format, args}}),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()
end
