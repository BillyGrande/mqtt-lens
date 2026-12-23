defmodule MqttLensWeb.MetricsTest do
  @moduledoc """
  GET /metrics of the ops endpoint (ml-y05.35.3.2, criteria 1, 2, 3, 5 and 6).

  Specs: architecture/observability.md (Prometheus metrics), architecture/resource-safety.md
  ("Store limits", "Telemetry events", "Atom safety"), architecture/overview.md (row Metrics).

  ## Contract: the text

  The Prometheus text format 0.0.4: for each metric one HELP line, one TYPE line and then all
  its series. Each metric is a counter (its name ends with `_total`) or a gauge.

  | Metric | Type | Label |
  |---|---|---|
  | `mqtt_lens_ingest_stored_messages_total` | counter | none |
  | `mqtt_lens_ingest_stored_bytes_total` | counter | none |
  | `mqtt_lens_ingest_dropped_messages_total` | counter | `reason` |
  | `mqtt_lens_store_evicted_entries_total` | counter | `kind` |
  | `mqtt_lens_store_evicted_bytes_total` | counter | `kind` |
  | `mqtt_lens_dispatcher_resyncs_total` | counter | none |
  | `mqtt_lens_broker_connected` | gauge, 1 or 0 | none |
  | `mqtt_lens_store_topics`, `mqtt_lens_store_topics_limit` | gauge | none |
  | `mqtt_lens_store_entries`, `mqtt_lens_store_entries_limit` | gauge | none |
  | `mqtt_lens_store_bytes`, `mqtt_lens_store_bytes_limit` | gauge | none |
  | `mqtt_lens_live_sockets` | gauge | none |
  | `mqtt_lens_vm_atoms`, `mqtt_lens_vm_processes` | gauge | none |
  | `mqtt_lens_vm_memory_bytes` (the total) | gauge | none |

    * The limits come from the app env `:limits`, or from the defaults of
      `MqttLens.Config.Limits`. The limit of the entries is
      `max_topics * history_per_topic`. The limit of the bytes is `byte_budget`.
    * The label values are the atoms of architecture/resource-safety.md, "Telemetry events".
      An event with another value goes to the label value `other`, or it is not counted.
    * The gauges have the value of the time of the scrape. A scrape does not call the `Store`
      or the `Broker`, and it does not read the tables with topics.
    * `mqtt_lens_broker_connected` is 1 only while the process that sent the last `:up` event
      is alive and has sent no `:down` event. A `Broker` that crashes sends no `:down` event.

  ## Contract: the processes

    * All processes are below the supervisor `MqttLensWeb.Telemetry`. It can stop and start
      again at any time, and each of its children too.
    * A stop of a child does not change `mqtt_lens_broker_connected`. The counters can start
      from 0 again.
    * An event does not send a message to a process for each message of the broker, so a slow
      process does not collect them.

  Not async: the tests restart `MqttLensWeb.Telemetry`, use the registered names of the ingest
  processes and trace all processes.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.Dispatcher
  alias MqttLens.FakeMqttClient
  alias MqttLens.Store
  alias MqttLens.TestApp
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.StoreFixtures

  @endpoint MqttLensWeb.OpsEndpoint

  @moduletag :capture_log

  @stored_event [:mqtt_lens, :ingest, :stored]
  @dropped_event [:mqtt_lens, :ingest, :dropped]
  @evicted_event [:mqtt_lens, :store, :evicted]
  @resync_event [:mqtt_lens, :dispatcher, :resync]
  @connection_event [:mqtt_lens, :broker, :connection]

  @stored "mqtt_lens_ingest_stored_messages_total"
  @stored_bytes "mqtt_lens_ingest_stored_bytes_total"
  @dropped "mqtt_lens_ingest_dropped_messages_total"
  @evicted "mqtt_lens_store_evicted_entries_total"
  @evicted_bytes "mqtt_lens_store_evicted_bytes_total"
  @resyncs "mqtt_lens_dispatcher_resyncs_total"
  @connected "mqtt_lens_broker_connected"

  @types %{
    @stored => "counter",
    @stored_bytes => "counter",
    @dropped => "counter",
    @evicted => "counter",
    @evicted_bytes => "counter",
    @resyncs => "counter",
    @connected => "gauge",
    "mqtt_lens_store_topics" => "gauge",
    "mqtt_lens_store_topics_limit" => "gauge",
    "mqtt_lens_store_entries" => "gauge",
    "mqtt_lens_store_entries_limit" => "gauge",
    "mqtt_lens_store_bytes" => "gauge",
    "mqtt_lens_store_bytes_limit" => "gauge",
    "mqtt_lens_live_sockets" => "gauge",
    "mqtt_lens_vm_atoms" => "gauge",
    "mqtt_lens_vm_processes" => "gauge",
    "mqtt_lens_vm_memory_bytes" => "gauge"
  }

  @reasons [
    :queue_full,
    :topic_too_long,
    :topic_invalid,
    :max_topics,
    :store_timeout,
    :store_down
  ]
  @kinds [:history, :payload]

  # The label values that can be in the text, for each label.
  @label_values %{
    "reason" => ["other" | Enum.map(@reasons, &Atom.to_string/1)],
    "kind" => ["other" | Enum.map(@kinds, &Atom.to_string/1)]
  }

  @max_series 64

  # The tables of the Store that have one row or more for each topic.
  @topic_tables [Store.Entries, Store.Topics, Store.HistoryIndex, Store.PayloadIndex]

  @host "metrics-host-51d7.example.org"
  @username "metrics-user-8c02"
  @client_id "metrics-client-3e9b"

  # A new supervisor for each test, so the restarts of one test do not count in the next one.
  setup do
    restart_telemetry(fn -> :ok end)
    :ok
  end

  # --- criterion 1 ------------------------------------------------------------------------

  describe "the text format (criterion 1)" do
    test "the content type is text/plain with version 0.0.4" do
      conn = get(build_conn(), "/metrics")

      assert conn.status == 200
      assert [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ ~r/\Atext\/plain; version=0\.0\.4(; charset=utf-8)?\z/
    end

    test "each metric has one HELP line, one TYPE line and then its series" do
      send_all_events()
      scrape = scrape()

      assert scrape.samples != []

      for {name, type} <- scrape.types do
        assert type in ["counter", "gauge"]
        assert String.ends_with?(name, "_total") == (type == "counter"), "#{name} is a #{type}"
      end
    end

    test "the public endpoint does not have it" do
      conn = dispatch(build_conn(), MqttLensWeb.Endpoint, :get, "/metrics", nil)

      assert conn.status == 404
      refute conn.resp_body =~ "mqtt_lens_"
    end

    test "the parser of this test refuses a wrong text (self-check of the test)" do
      good = "# HELP a_total Text.\n# TYPE a_total counter\na_total{reason=\"x\"} 1\na_total 2\n"
      assert %{samples: [{"a_total", %{"reason" => "x"}, 1}, {"a_total", %{}, 2}]} = parse!(good)

      for bad <- [
            "",
            "a_total 1\n",
            "# TYPE a_total counter\na_total 1\n",
            "# HELP a_total Text.\na_total 1\n",
            "# HELP a_total Text.\n# TYPE a_total counter\na_total 1",
            "# HELP a_total Text.\n# TYPE a_total counter\na_total one\n",
            "# HELP a_total Text.\n# TYPE a_total counter\na_total 1\na_total 2\n",
            "# HELP a_total Text.\n# TYPE a_total counter\nb_total 1\n",
            good <> good
          ] do
        assert_raise ExUnit.AssertionError, fn -> parse!(bad) end
      end
    end
  end

  # --- criterion 2 ------------------------------------------------------------------------

  describe "the metrics (criterion 2)" do
    test "all metrics of the contract are there with their type" do
      send_all_events()
      scrape = scrape()

      for {name, type} <- @types do
        assert scrape.types[name] == type, "#{name}: #{inspect(scrape.types[name])}"
        assert Enum.any?(scrape.samples, &(elem(&1, 0) == name)), "#{name} has no series"
      end
    end

    test "messages stored: the number and the bytes" do
      StoreFixtures.start_test_store()
      count = counter(@stored)
      bytes = counter(@stored_bytes)

      for topic <- ["a/1", "a/2", "a/1"], do: StoreFixtures.put_message!(topic, "12345")

      await(@stored, count + 3)
      await(@stored_bytes, bytes + 3 * (Store.overhead_bytes() + 3 + 5))
    end

    for reason <- @reasons do
      @reason reason
      test "messages dropped with the reason #{reason}" do
        labels = %{"reason" => Atom.to_string(@reason)}
        others = for r <- @reasons -- [@reason], do: %{"reason" => Atom.to_string(r)}
        before = counter(@dropped, labels)
        others_before = Enum.map(others, &counter(@dropped, &1))

        :telemetry.execute(@dropped_event, %{count: 1}, %{reason: @reason})
        :telemetry.execute(@dropped_event, %{count: 4}, %{reason: @reason})

        await(@dropped, labels, before + 5)
        assert Enum.map(others, &counter(@dropped, &1)) == others_before
      end
    end

    test "entries and bytes evicted by kind" do
      for {kind, entries, bytes} <- [{:history, 2, 1_300}, {:payload, 3, 700}] do
        labels = %{"kind" => Atom.to_string(kind)}
        before = counter(@evicted, labels)
        before_bytes = counter(@evicted_bytes, labels)

        :telemetry.execute(@evicted_event, %{entries: entries, bytes: bytes}, %{kind: kind})

        await(@evicted, labels, before + entries)
        await(@evicted_bytes, labels, before_bytes + bytes)
      end
    end

    test "an eviction of the real Store" do
      StoreFixtures.start_test_store(StoreFixtures.small_store_opts())
      labels = %{"kind" => "payload"}
      before = counter(@evicted, labels)

      StoreFixtures.put_message!("evicted/first", String.duplicate("p", 1_000))
      StoreFixtures.fill_until_evicted!("evicted/first", "evicted/fill")

      wait_until(fn -> counter(@evicted, labels) > before end)
    end

    test "resyncs of the real Dispatcher" do
      start_supervised!({Dispatcher, batch_max: 1, batch_interval_ms: 50})
      before = counter(@resyncs)

      for seq <- 1..5, do: Dispatcher.push("resync/topic", seq)

      wait_until(fn -> counter(@resyncs) > before end)
    end

    test "events from many processes at the same time are all counted" do
      before = counter(@stored)

      1..8
      |> Enum.map(fn _ ->
        Task.async(fn ->
          for _ <- 1..1_000, do: :telemetry.execute(@stored_event, %{count: 1, bytes: 1}, %{})
        end)
      end)
      |> Task.await_many(30_000)

      await(@stored, before + 8_000)
    end

    test "topics, entries and bytes of the Store" do
      StoreFixtures.start_test_store()
      for topic <- ["s/1", "s/2", "s/1"], do: StoreFixtures.put_message!(topic, "payload")

      assert %{topics: 2, entries: 3, bytes: bytes} = Store.stats()
      await("mqtt_lens_store_topics", 2)
      await("mqtt_lens_store_entries", 3)
      await("mqtt_lens_store_bytes", bytes)
    end

    test "the default limits of the Store" do
      put_env(:limits, nil)
      restart_telemetry(fn -> :ok end)
      limits = Limits.load!(%{})

      scrape = scrape()

      assert value(scrape, "mqtt_lens_store_topics_limit") == limits.max_topics

      assert value(scrape, "mqtt_lens_store_entries_limit") ==
               limits.max_topics * limits.history_per_topic

      assert value(scrape, "mqtt_lens_store_bytes_limit") == limits.byte_budget
    end

    test "the limits of the config" do
      limits =
        Limits.load!(%{
          "limits" => %{
            "max_topics" => 1_234,
            "history_per_topic" => 7,
            "byte_budget" => 300_000_000
          }
        })

      put_env(:limits, limits)
      restart_telemetry(fn -> :ok end)
      opts = Map.take(limits, [:max_topics, :history_per_topic, :byte_budget])
      StoreFixtures.start_test_store(Map.to_list(opts))

      scrape = scrape()

      assert value(scrape, "mqtt_lens_store_topics_limit") == 1_234
      assert value(scrape, "mqtt_lens_store_entries_limit") == 1_234 * 7
      assert value(scrape, "mqtt_lens_store_bytes_limit") == 300_000_000
    end

    test "a scrape with no Store gives 0 topics" do
      assert Process.whereis(Store) == nil

      scrape = scrape()

      assert value(scrape, "mqtt_lens_store_topics") == 0
      assert value(scrape, "mqtt_lens_store_entries") == 0
      assert value(scrape, "mqtt_lens_store_bytes") == 0
    end

    test "LiveView sockets" do
      before = LiveLimits.socket_count()
      await("mqtt_lens_live_sockets", before)

      # Two slots, as MqttLensWeb.LiveLimits takes them for two sockets.
      for slot <- [:metrics_test_1, :metrics_test_2] do
        {:ok, _owner} = Registry.register(LiveLimits.Registry, {:total, slot}, nil)
      end

      assert LiveLimits.socket_count() == before + 2
      await("mqtt_lens_live_sockets", before + 2)

      Registry.unregister(LiveLimits.Registry, {:total, :metrics_test_1})
      await("mqtt_lens_live_sockets", before + 1)
    end

    test "atoms, processes and memory of the VM at the time of the scrape" do
      scrape()
      waiting = for _ <- 1..500, do: spawn_link(fn -> Process.sleep(:infinity) end)
      atoms = :erlang.system_info(:atom_count)
      processes = :erlang.system_info(:process_count)

      scrape = scrape()

      assert value(scrape, "mqtt_lens_vm_atoms") in atoms..:erlang.system_info(:atom_count)
      assert_in_delta value(scrape, "mqtt_lens_vm_processes"), processes, 100
      memory = :erlang.memory(:total)
      assert_in_delta value(scrape, "mqtt_lens_vm_memory_bytes"), memory, memory / 2

      for pid <- waiting do
        Process.unlink(pid)
        Process.exit(pid, :kill)
      end
    end
  end

  # --- criterion 2: the broker connection -------------------------------------------------

  describe "the broker connection (criterion 2)" do
    setup :start_ingest_stack

    test "it is 0 with no connection, 1 when the Broker is up and 0 when it is lost" do
      await(@connected, 0)

      %{client: client} = start_connected()
      await(@connected, 1)

      refuse_connections()
      FakeMqttClient.server_disconnect(client, 0x8B)
      assert_receive {:fake_mqtt, :connect, nil, _opts}, 5_000
      await(@connected, 0)
    end

    test "it is 1 again after a new connection" do
      %{client: client} = start_connected()
      FakeMqttClient.server_disconnect(client, 0x8B)

      assert_receive {:fake_mqtt, :connect, new_client, _opts} when is_pid(new_client), 5_000
      await(@connected, 1)
    end

    test "it is 0 after a crash of the Broker, also while the new Broker cannot connect" do
      %{broker: broker} = start_connected()
      await(@connected, 1)

      refuse_connections()
      ref = Process.monitor(broker)
      Process.exit(broker, :kill)
      assert_receive {:DOWN, ^ref, :process, ^broker, :killed}, 5_000
      await(@connected, 0)

      new_broker = start_broker()
      assert_receive {:fake_mqtt, :connect, nil, _opts}, 5_000
      :sys.get_state(new_broker)
      assert Process.alive?(new_broker)
      assert value(scrape(), @connected) == 0
    end

    test "it stays 1 when the children of the telemetry supervisor start again" do
      start_connected()
      await(@connected, 1)

      kill_children()

      await(@connected, 1)
    end
  end

  # --- criterion 3 ------------------------------------------------------------------------

  describe "no external value (criterion 3)" do
    setup :start_ingest_stack

    test "random topics and payloads add no series and are not in the text" do
      send_all_events()
      before = series(scrape())
      %{client: client} = start_connected()
      secret = Base.encode16(:crypto.strong_rand_bytes(8))
      stored = counter(@stored)
      too_long = counter(@dropped, %{"reason" => "topic_too_long"})
      invalid = counter(@dropped, %{"reason" => "topic_invalid"})

      FakeMqttClient.publish_many(client, 300, fn n ->
        {"plant-#{secret}/#{n}", "payload-#{secret}-#{n}"}
      end)

      FakeMqttClient.publish(client, String.duplicate("long-#{secret}", 200), "x")
      FakeMqttClient.publish(client, "wildcard-#{secret}/#", "x")

      await(@stored, stored + 300)
      await(@dropped, %{"reason" => "topic_too_long"}, too_long + 1)
      await(@dropped, %{"reason" => "topic_invalid"}, invalid + 1)

      {scrape, body} = scrape_with_body()
      assert series(scrape) == before

      for text <- [secret, "plant-", "wildcard-", @host, @username, @client_id] do
        refute body =~ text
      end
    end

    test "events with an unknown reason, kind or state add no series for each value" do
      send_all_events()
      # An unknown value can add the one series "other".
      unknown_events("first")
      before = series(scrape())

      for n <- 1..200, do: unknown_events("outside-value-#{n}")

      {scrape, body} = scrape_with_body()
      assert series(scrape) == before
      refute body =~ ~r/outside[-_]/
    end

    test "the labels and their values are a fixed set, and the number of series has a limit" do
      send_all_events()
      scrape = scrape()

      assert length(scrape.samples) in 1..@max_series

      for {name, labels, _value} <- scrape.samples, {label, value} <- labels do
        assert value in Map.get(@label_values, label, []), "#{name} has #{label}=#{value}"
      end
    end
  end

  # --- criterion 5 ------------------------------------------------------------------------

  describe "max_topics of the real Store (criterion 5)" do
    test "each drop is counted, and a known topic is not dropped" do
      StoreFixtures.start_test_store(StoreFixtures.small_store_opts())
      labels = %{"reason" => "max_topics"}
      before = counter(@dropped, labels)
      stored = counter(@stored)

      for n <- 1..10, do: StoreFixtures.put_message!("known/#{n}", "x")
      for n <- 1..7, do: assert(put("new/#{n}") == {:dropped, :max_topics})
      assert {:ok, _seq} = put("known/1")

      await(@dropped, labels, before + 7)
      await(@stored, stored + 11)
      await("mqtt_lens_store_topics", 10)
    end
  end

  # --- criterion 6 ------------------------------------------------------------------------

  describe "a crash or a restart (criterion 6)" do
    setup do
      assert is_pid(TestApp.start_ingest())
      on_exit(&TestApp.stop_ingest/0)
      :ok
    end

    test "a kill of each child does not stop the ingest, and the events count again" do
      ingest = ingest_pids()

      kill_children()

      assert {:ok, _seq} = put("crash/after")
      assert ingest_pids() == ingest
      assert_counts_again()
    end

    test "events while a child is stopped do not stop the ingest, and later events count" do
      ingest = ingest_pids()

      for {id, _pid} <- children() do
        :ok = Supervisor.terminate_child(MqttLensWeb.Telemetry, id)
        for n <- 1..3, do: assert({:ok, _seq} = put("child-stopped/#{n}"))
        send_all_events()
        {:ok, _pid} = Supervisor.restart_child(MqttLensWeb.Telemetry, id)

        assert_counts_again()
      end

      assert ingest_pids() == ingest
    end

    test "events while the telemetry supervisor is stopped do not stop the ingest" do
      ingest = ingest_pids()

      restart_telemetry(fn ->
        for n <- 1..3, do: assert({:ok, _seq} = put("supervisor-stopped/#{n}"))
        send_all_events()
      end)

      assert ingest_pids() == ingest
      assert_counts_again()
    end

    test "a wrong event does not stop the count of the next events" do
      for event <- [
            @stored_event,
            @dropped_event,
            @evicted_event,
            @resync_event,
            @connection_event
          ],
          measurements <- [
            %{},
            %{count: nil, bytes: nil, entries: nil},
            %{count: "x", bytes: "x", entries: "x"},
            %{count: -1, bytes: -1, entries: -1},
            %{count: 1.5, bytes: 1.5, entries: 1.5}
          ],
          metadata <- [
            %{},
            %{reason: nil, kind: nil, state: nil},
            %{reason: {:a, "b"}, kind: ["c"], state: %{}},
            %{reason: :max_topics, kind: :history, state: :up}
          ] do
        :telemetry.execute(event, measurements, metadata)
      end

      assert_counts_again()
      :telemetry.execute(@connection_event, %{count: 1}, %{state: :up})
      await(@connected, 1)
      :telemetry.execute(@connection_event, %{count: 1}, %{state: :down})
      await(@connected, 0)
    end

    test "a slow child does not stop the ingest and does not collect the events" do
      pids = for {_id, pid} <- children(), do: pid
      before = counter(@stored)
      for pid <- pids, do: :erlang.suspend_process(pid)

      try do
        for n <- 1..20, do: assert({:ok, _seq} = put("slow/#{n}"))

        for _ <- 1..5_000 do
          :telemetry.execute(@stored_event, %{count: 1, bytes: 1}, %{})
          :telemetry.execute(@dropped_event, %{count: 1}, %{reason: :queue_full})
        end

        for pid <- pids do
          {:message_queue_len, length} = Process.info(pid, :message_queue_len)
          assert length < 100, "#{length} messages wait in a child of the telemetry supervisor"
        end
      after
        for pid <- pids, do: :erlang.resume_process(pid)
      end

      await(@stored, before + 5_020)
    end
  end

  describe "the cost of a scrape (criterion 6)" do
    test "with 50 000 topics it does not read the tables with topics" do
      StoreFixtures.start_test_store()
      for n <- 1..50_000, do: {:ok, _seq} = put("scrape/#{n}")
      dropped = counter(@dropped, %{"reason" => "max_topics"})
      assert put("scrape/one-more") == {:dropped, :max_topics}

      {scrape, calls} = trace_topic_reads(fn -> scrape() end)

      assert calls == []
      assert value(scrape, "mqtt_lens_store_topics") == 50_000
      assert value(scrape, "mqtt_lens_store_topics_limit") == 50_000
      await(@dropped, %{"reason" => "max_topics"}, dropped + 1)
    end

    test "the trace sees a read of the topics (self-check of the test)" do
      StoreFixtures.start_test_store()
      StoreFixtures.put_message!("trace/1", "x")

      {topics, calls} = trace_topic_reads(fn -> Store.topics() end)
      assert topics == ["trace/1"]
      assert {Store, :topics} in calls
      assert {:ets, :select} in calls

      {_first, calls} = trace_topic_reads(fn -> :ets.first(Store.Topics) end)
      assert calls == [{:ets, :first}]

      assert {%{topics: 1}, []} = trace_topic_reads(fn -> Store.stats() end)
    end

    test "it does not wait for the Store" do
      StoreFixtures.start_test_store()
      StoreFixtures.put_message!("busy/1", "x")
      :ok = :sys.suspend(Store)

      try do
        scrape = Task.await(Task.async(fn -> scrape() end), 5_000)
        assert value(scrape, "mqtt_lens_store_topics") == 1
      after
        :sys.resume(Store)
      end
    end
  end

  # --- events -----------------------------------------------------------------------------

  # One event for each series, so that a series that starts with its first event is there.
  defp send_all_events do
    :telemetry.execute(@stored_event, %{count: 1, bytes: 1}, %{})
    :telemetry.execute(@resync_event, %{count: 1}, %{})

    for reason <- @reasons,
        do: :telemetry.execute(@dropped_event, %{count: 1}, %{reason: reason})

    for kind <- @kinds,
        do: :telemetry.execute(@evicted_event, %{entries: 1, bytes: 1}, %{kind: kind})

    :ok
  end

  defp unknown_events(value) do
    for v <- [value, {:unknown, value}, :outside_atom] do
      :telemetry.execute(@dropped_event, %{count: 1}, %{reason: v, topic: value})
      :telemetry.execute(@evicted_event, %{entries: 1, bytes: 1}, %{kind: v, topic: value})
      :telemetry.execute(@connection_event, %{count: 1}, %{state: v, host: value})
      :telemetry.execute(@stored_event, %{count: 1, bytes: 1}, %{topic: v})
      :telemetry.execute(@resync_event, %{count: 1}, %{topic: v})
    end
  end

  # Each event type is counted from now on. The first events can come before the handlers.
  defp assert_counts_again do
    metrics = [
      {@stored, %{}},
      {@stored_bytes, %{}},
      {@resyncs, %{}},
      {@dropped, %{"reason" => "max_topics"}},
      {@evicted, %{"kind" => "history"}},
      {@evicted_bytes, %{"kind" => "payload"}}
    ]

    before = scrape()

    wait_until(fn ->
      send_all_events()
      now = scrape()
      Enum.all?(metrics, fn {m, l} -> value(now, m, l, 0) > value(before, m, l, 0) end)
    end)
  end

  # --- processes --------------------------------------------------------------------------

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

  # Kills each child one time and waits until the supervisor started it again.
  defp kill_children do
    for {id, pid} <- children() do
      Process.exit(pid, :kill)
      wait_until(fn -> Enum.any?(children(), &(elem(&1, 0) == id and elem(&1, 1) != pid)) end)
    end
  end

  defp ingest_pids do
    {_id, supervisor} = TestApp.ingest_child()
    pids = [supervisor, Process.whereis(Store), Process.whereis(Dispatcher)]
    assert Enum.all?(pids, &is_pid/1)
    pids
  end

  defp put(topic), do: Store.put(%{topic: topic, payload: "x", retain: false, qos: 0})

  defp start_ingest_stack(_context) do
    start_supervised!({FakeMqttClient, test_pid: self()})
    StoreFixtures.start_test_store()
    start_supervised!({Dispatcher, batch_max: 500, batch_interval_ms: 50})
    :ok
  end

  defp start_broker do
    config = %{
      host: @host,
      port: 1883,
      tls: false,
      ca_file: nil,
      anonymous: false,
      username: @username,
      password: fn -> "metrics-test-example-only" end,
      protocol_version: "5.0",
      client_id: @client_id,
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
  end

  defp start_connected do
    broker = start_broker()
    assert_receive {:fake_mqtt, :connect, client, _opts} when is_pid(client), 5_000
    assert_receive {:fake_mqtt, :subscribe, ^client, _topics}, 5_000
    # Handled after the connect, so the Broker has sent its event.
    :sys.get_state(broker)
    %{broker: broker, client: client}
  end

  defp refuse_connections,
    do: FakeMqttClient.push_connect_results(List.duplicate({:error, :econnrefused}, 100))

  defp put_env(key, value) do
    old = Application.fetch_env(:mqtt_lens, key)

    if value == nil,
      do: Application.delete_env(:mqtt_lens, key),
      else: Application.put_env(:mqtt_lens, key, value)

    on_exit(fn ->
      case old do
        {:ok, old} -> Application.put_env(:mqtt_lens, key, old)
        :error -> Application.delete_env(:mqtt_lens, key)
      end

      restart_telemetry(fn -> :ok end)
    end)
  end

  # --- trace ------------------------------------------------------------------------------

  # The calls of all processes, while `fun` runs, that read topics: the read functions of the
  # Store, and each function of :ets (not :ets.info) with a table of @topic_tables.
  defp trace_topic_reads(fun) do
    session = :trace.session_create(:metrics_test, self(), [])

    try do
      for {name, arity} <- [topics: 0, last: 1, history: 1, count: 1],
          do: assert(:trace.function(session, {Store, name, arity}, true, [:local]) == 1)

      for {name, arity} <- :ets.module_info(:exports),
          arity > 0 and name not in [:info, :module_info] do
        :trace.function(session, {:ets, name, arity}, topic_table_spec(arity), [:local])
      end

      :trace.process(session, :all, true, [:call])
      # The tracer (this process) is never traced, so `fun` runs in a different process.
      result = fun |> Task.async() |> Task.await(30_000)
      ref = :trace.delivered(session, :all)
      assert_receive {:trace_delivered, :all, ^ref}, 5_000
      {result, traced_calls([])}
    after
      :trace.session_destroy(session)
    end
  end

  defp topic_table_spec(arity) do
    for table <- @topic_tables,
        do: {[table | List.duplicate(:_, arity - 1)], [], []}
  end

  defp traced_calls(calls) do
    receive do
      {:trace, _pid, :call, {module, name, _args}} -> traced_calls([{module, name} | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  # --- scrape -----------------------------------------------------------------------------

  defp scrape, do: elem(scrape_with_body(), 0)

  defp scrape_with_body do
    conn = get(build_conn(), "/metrics")
    assert conn.status == 200
    {parse!(conn.resp_body), conn.resp_body}
  end

  defp value(scrape, name, labels \\ %{}, default \\ nil) do
    Enum.find_value(scrape.samples, default, fn
      {^name, ^labels, value} -> value
      _other -> nil
    end)
  end

  # A counter with no event can have no series.
  defp counter(name, labels \\ %{}), do: value(scrape(), name, labels, 0)

  defp series(scrape),
    do: scrape.samples |> Enum.map(fn {name, labels, _} -> {name, labels} end) |> Enum.sort()

  defp await(name, expected), do: await(name, %{}, expected)

  defp await(name, labels, expected) do
    wait_until(
      fn -> value(scrape(), name, labels) == expected end,
      fn ->
        "#{name} #{inspect(labels)} is #{inspect(value(scrape(), name, labels))}, " <>
          "expected #{expected}"
      end
    )
  end

  defp wait_until(fun, message \\ fn -> "condition not met in time" end, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk(message.())

      true ->
        Process.sleep(10)
        wait_until(fun, message, tries - 1)
    end
  end

  # A strict parser of the text format 0.0.4 for counters and gauges.
  defp parse!(body) do
    assert body != "", "the text is empty"
    assert String.ends_with?(body, "\n"), "the last line has no line feed"

    {types, samples} =
      body
      |> String.split("\n", trim: true)
      |> Enum.map(&parse_line!/1)
      |> Enum.chunk_by(&elem(&1, 1))
      |> Enum.reduce({%{}, []}, fn lines, {types, samples} ->
        assert [{:help, name}, {:type, name, type} | [_ | _] = series] = lines
        refute Map.has_key?(types, name), "#{name} is there two times"

        series =
          for line <- series do
            assert {:sample, ^name, labels, value} = line
            {name, labels, value}
          end

        {Map.put(types, name, type), samples ++ series}
      end)

    keys = Enum.map(samples, fn {name, labels, _value} -> {name, labels} end)
    assert keys == Enum.uniq(keys), "a series is there two times"
    %{types: types, samples: samples}
  end

  @name "[a-zA-Z_:][a-zA-Z0-9_:]*"

  defp parse_line!("# HELP " <> rest = line) do
    assert [_, name] = Regex.run(~r/\A(#{@name}) \S.*\z/, rest), "wrong line: #{line}"
    {:help, name}
  end

  defp parse_line!("# TYPE " <> rest = line) do
    assert [_, name, type] = Regex.run(~r/\A(#{@name}) (counter|gauge)\z/, rest),
           "wrong line: #{line}"

    {:type, name, type}
  end

  defp parse_line!(line) do
    assert [_, name, labels, value] =
             Regex.run(~r/\A(#{@name})(?:\{([^{}]+)\})? (\S+)\z/, line),
           "wrong line: #{line}"

    {:sample, name, parse_labels!(labels), parse_value!(value)}
  end

  defp parse_labels!(""), do: %{}

  defp parse_labels!(labels) do
    pairs =
      for pair <- String.split(labels, ",") do
        assert [_, label, value] = Regex.run(~r/\A([a-z_]+)="([^"\\]*)"\z/, pair),
               "wrong label: #{pair}"

        {label, value}
      end

    assert length(pairs) == map_size(Map.new(pairs)), "a label is there two times"
    Map.new(pairs)
  end

  defp parse_value!(text) do
    with :error <- whole(Integer.parse(text)),
         :error <- whole(Float.parse(text)),
         do: flunk("wrong value: #{text}")
  end

  defp whole({number, ""}), do: number
  defp whole(_other), do: :error
end
