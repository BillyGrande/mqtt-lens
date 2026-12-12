defmodule MqttLens.ApplicationTest do
  @moduledoc """
  Tests of the application tree (ml-mna.6): the ingest supervisor, its restart behaviour,
  the message queue data of the ingest processes, the anonymous broker warning (T19), the
  telemetry metrics and the logger settings.

  Spec: architecture/supervision-tree.md ("Start order"), features/broker-ingest.md
  ("Anonymous broker access (opt-in)"), architecture/resource-safety.md ("Telemetry events",
  "Process limits"), architecture/observability.md ("Crash reports and library log events").

  The tests are not async: they stop and start the application and use registered names.
  `test/test_helper.exs` stops the ingest supervisor after the application start; these tests
  start it with `MqttLens.TestApp`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MqttLens.TestApp

  @moduletag :capture_log

  @app_source "lib/mqtt_lens/application.ex"

  # A port with no listener: the Broker gets connection refused and retries with backoff.
  defp closed_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp tmp_dir(context) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "mqtt-lens-app-test-#{context.line}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp broker_config(context, anonymous) do
    dir = tmp_dir(context)

    table = %{
      "host" => "127.0.0.1",
      "port" => closed_port(),
      "client_id" => "app-test-#{System.unique_integer([:positive])}"
    }

    table =
      if anonymous do
        Map.put(table, "anonymous", true)
      else
        File.write!(Path.join(dir, "mqtt_password"), "app-test-example-only\n")
        Map.put(table, "username", "app-test-example-only")
      end

    MqttLens.Config.Broker.load!(%{"broker" => table}, dir)
  end

  defp limits, do: MqttLens.Config.Limits.load!(%{})

  # Start the application as in :dev and :prod: with the Broker.
  defp start_with_broker(context, anonymous \\ false) do
    env = [start_broker: true, broker: broker_config(context, anonymous), limits: limits()]
    old = TestApp.restart_app(env)
    on_exit(fn -> TestApp.restore_app(old) end)
    :ok
  end

  defp start_test_ingest do
    pid = TestApp.start_ingest()
    on_exit(fn -> TestApp.stop_ingest() end)
    pid
  end

  defp ingest! do
    assert {_id, pid} = TestApp.ingest_child(),
           "the application has no ingest supervisor (a :supervisor child with MqttLens.Store)"

    pid
  end

  defp child_ids(sup) do
    sup |> Supervisor.which_children() |> Enum.map(&elem(&1, 0)) |> Enum.reverse()
  end

  # The strategy field of the OTP supervisor state record.
  defp strategy(sup), do: sup |> :sys.get_state() |> elem(2)

  defp wait_until(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(10)
        do_wait(fun, deadline)
    end
  end

  # --- criterion 1: child list, order and strategy ------------------------------------------

  describe "ingest supervisor (criterion 1)" do
    test "in :dev and :prod (start_broker on) it has Store, Dispatcher, Broker in this order",
         context do
      start_with_broker(context)
      sup = ingest!()

      assert child_ids(sup) == [MqttLens.Store, MqttLens.Dispatcher, MqttLens.Broker]
      assert strategy(sup) == :rest_for_one
    end

    test "it starts after Phoenix.PubSub and before the endpoints", context do
      start_with_broker(context)
      {ingest_id, _pid} = TestApp.ingest_child()
      ids = child_ids(MqttLens.Supervisor)

      pubsub = Enum.find_index(ids, &(&1 == Phoenix.PubSub.Supervisor))
      ingest = Enum.find_index(ids, &(&1 == ingest_id))
      endpoint = Enum.find_index(ids, &(&1 == MqttLensWeb.Endpoint))
      ops = Enum.find_index(ids, &(&1 == MqttLensWeb.OpsEndpoint))

      assert is_integer(pubsub) and is_integer(ingest)
      assert pubsub < ingest
      assert ingest < endpoint
      assert ingest < ops
    end

    test "in :test it has Store and Dispatcher and no Broker" do
      assert Application.get_env(:mqtt_lens, :start_broker) == false
      start_test_ingest()
      sup = ingest!()

      assert child_ids(sup) == [MqttLens.Store, MqttLens.Dispatcher]
      assert strategy(sup) == :rest_for_one
      assert Process.whereis(MqttLens.Broker) == nil
    end

    test "config/test.exs sets start_broker false, :dev and :prod do not" do
      for {env, expected} <- [dev: [nil, true], prod: [nil, true], test: [false]] do
        config = Config.Reader.read!("config/config.exs", env: env, target: :host)
        value = get_in(config, [:mqtt_lens, :start_broker])
        assert value in expected, "start_broker in #{env} is #{inspect(value)}"
      end
    end
  end

  # --- criterion 1a: restart after a Store crash ------------------------------------------

  describe "restart (criterion 1a)" do
    test "after a kill of the Store, Store and Dispatcher get new pids and a resync goes out" do
      start_test_ingest()
      store = Process.whereis(MqttLens.Store)
      dispatcher = Process.whereis(MqttLens.Dispatcher)
      assert is_pid(store) and is_pid(dispatcher)

      :ok = MqttLens.Dispatcher.subscribe()
      # Drop the resync of the first start.
      MqttLens.Dispatcher.drain()

      Process.exit(store, :kill)

      assert_receive {:mqtt_lens, :resync}, 2_000

      assert wait_until(fn ->
               new_store = Process.whereis(MqttLens.Store)
               new_dispatcher = Process.whereis(MqttLens.Dispatcher)

               is_pid(new_store) and new_store != store and is_pid(new_dispatcher) and
                 new_dispatcher != dispatcher
             end)
    end

    test "Store reads do not raise during the restart" do
      start_test_ingest()
      store = Process.whereis(MqttLens.Store)

      assert {:ok, _seq} =
               MqttLens.Store.put(%{topic: "a/b", payload: "x", retain: false, qos: 0})

      parent = self()

      reader =
        spawn(fn ->
          result =
            try do
              reads(System.monotonic_time(:millisecond) + 500)
              :ok
            rescue
              e -> {:raised, e.__struct__}
            catch
              kind, _ -> {:raised, kind}
            end

          send(parent, {:reads, result})
        end)

      Process.sleep(20)
      Process.exit(store, :kill)

      assert_receive {:reads, :ok}, 5_000
      refute Process.alive?(reader)
      assert wait_until(fn -> is_pid(Process.whereis(MqttLens.Store)) end)
    end
  end

  defp reads(deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      _ = MqttLens.Store.last("a/b")
      _ = MqttLens.Store.history("a/b")
      _ = MqttLens.Store.topics()
      _ = MqttLens.Store.stats()
      reads(deadline)
    end
  end

  # --- criterion 1c --------------------------------------------------------------------------

  test "Store.overhead_bytes/0 equals Config.Limits.overhead_bytes/0 (criterion 1c)" do
    assert MqttLens.Store.overhead_bytes() == MqttLens.Config.Limits.overhead_bytes()
  end

  # --- criterion 1d: anonymous warning (T19) -----------------------------------------------

  defmodule InsecureProbe do
    @moduledoc false
    # A logger handler. It runs in the process that logs, so it sees whether the Store runs
    # at the time of the INSECURE: warning.
    def log(%{msg: msg}, %{config: %{test_pid: pid}}) do
      text =
        case msg do
          {:string, chardata} -> IO.chardata_to_string(chardata)
          {format, args} when is_list(args) -> format |> :io_lib.format(args) |> to_string()
          _ -> ""
        end

      if String.contains?(text, "INSECURE:") and String.contains?(text, "broker") do
        send(pid, {:insecure_logged, Process.whereis(MqttLens.Store)})
      end

      :ok
    rescue
      _ -> :ok
    end
  end

  describe "anonymous broker warning (criterion 1d)" do
    test "application.ex calls Config.Broker.log_startup_warning/1 one time" do
      source = File.read!(@app_source)
      calls = Regex.scan(~r/Broker\w*\.log_startup_warning/, source)
      assert length(calls) == 1
    end

    test "anonymous = true gives exactly one INSECURE: line, before the Store starts", context do
      :ok =
        :logger.add_handler(:insecure_probe, InsecureProbe, %{config: %{test_pid: self()}})

      on_exit(fn -> :logger.remove_handler(:insecure_probe) end)

      log = capture_log(fn -> start_with_broker(context, true) end)

      lines = log |> String.split("\n") |> Enum.filter(&String.contains?(&1, "INSECURE:"))
      assert length(lines) == 1, "INSECURE: lines: #{inspect(lines)}"

      assert_received {:insecure_logged, store_at_log_time}
      assert store_at_log_time == nil, "the warning came after the Store started"
      refute_received {:insecure_logged, _}
    end

    test "anonymous = false gives no INSECURE: text", context do
      log = capture_log(fn -> start_with_broker(context, false) end)
      refute log =~ "INSECURE:"
      assert ingest!()
    end
  end

  # --- criterion 2: off_heap ----------------------------------------------------------------

  test "Store, Dispatcher and Broker use message_queue_data :off_heap (criterion 2)", context do
    start_with_broker(context)
    ingest!()

    for name <- [MqttLens.Store, MqttLens.Dispatcher, MqttLens.Broker] do
      pid = Process.whereis(name)
      assert is_pid(pid), "#{inspect(name)} does not run"
      assert Process.info(pid, :message_queue_data) == {:message_queue_data, :off_heap}
    end
  end

  # --- criterion 3: telemetry metrics -------------------------------------------------------

  describe "telemetry metrics (criterion 3)" do
    # architecture/resource-safety.md, "Telemetry events": {event, measurements, metadata key}
    @events [
      {[:mqtt_lens, :ingest, :stored], [:count, :bytes], nil},
      {[:mqtt_lens, :ingest, :dropped], [:count], :reason},
      {[:mqtt_lens, :store, :evicted], [:entries, :bytes], :kind},
      {[:mqtt_lens, :dispatcher, :resync], [:count], nil},
      {[:mqtt_lens, :broker, :connection], [:count], :state}
    ]

    for {event, measurements, tag} <- @events, measurement <- measurements do
      @event event
      @measurement measurement
      @tag_key tag
      test "a metric for #{inspect(event)} #{measurement}" do
        metrics =
          Enum.filter(MqttLensWeb.Telemetry.metrics(), fn m ->
            m.event_name == @event and m.measurement == @measurement
          end)

        assert metrics != [], "no metric for #{inspect(@event)} #{@measurement}"

        if @tag_key do
          assert Enum.any?(metrics, &(@tag_key in &1.tags)),
                 "the metric for #{inspect(@event)} has no tag #{@tag_key}"
        end
      end
    end

    test "a metric for the atom count" do
      assert Enum.any?(MqttLensWeb.Telemetry.metrics(), &(List.last(&1.name) == :atom_count))
    end
  end

  # --- criterion 9d: log filter installed, handle_sasl_reports -----------------------------

  describe "logger settings (criterion 9d)" do
    test "MqttLens.LogFilter is a primary filter that runs before the logger translator" do
      filters = :logger.get_primary_config().filters
      ids = Enum.map(filters, &elem(&1, 0))

      mine =
        Enum.find_index(filters, fn {_id, {fun, _arg}} ->
          Function.info(fun, :module) == {:module, MqttLens.LogFilter}
        end)

      assert is_integer(mine), "no primary filter of MqttLens.LogFilter: #{inspect(ids)}"
      translator = Enum.find_index(ids, &(&1 == :logger_translator))
      assert is_integer(translator)
      assert mine < translator
    end

    test "the log filter stays after a restart of the application", context do
      start_with_broker(context)

      count =
        Enum.count(:logger.get_primary_config().filters, fn {_id, {fun, _arg}} ->
          Function.info(fun, :module) == {:module, MqttLens.LogFilter}
        end)

      assert count == 1
    end

    test "handle_sasl_reports is false in :dev, :test and :prod" do
      for env <- [:dev, :test, :prod] do
        config = Config.Reader.read!("config/config.exs", env: env, target: :host)
        value = get_in(config, [:logger, :handle_sasl_reports])
        assert value in [nil, false], "handle_sasl_reports in #{env} is #{inspect(value)}"
      end
    end
  end
end
