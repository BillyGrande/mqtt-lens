defmodule MqttLens.Integration.BrokerEmqxTest do
  @moduledoc """
  Integration tests of the ingest path against EMQX 6.2.2 (ml-mna.6, criteria 1b, 4 to 9c).

  `scripts/ci/integration.sh` starts EMQX from `deploy/docker-compose.yml` and runs
  `mix test --only emqx`. `test/test_helper.exs` excludes the tag `:emqx` from `make check`.

  EMQX (example values only, `deploy/emqx/**`): authentication on (built-in database,
  bootstrap users), anonymous off, file authorization:

    * app user `mqtt-lens`: deny publish on `#`, allow subscribe on `#`
    * test publisher user `test-publisher`: allow publish

  The env vars `MQTT_LENS_IT_HOST`, `MQTT_LENS_IT_PORT`, `MQTT_LENS_IT_APP_USER`,
  `MQTT_LENS_IT_APP_PASSWORD`, `MQTT_LENS_IT_PUB_USER` and `MQTT_LENS_IT_PUB_PASSWORD` change
  the defaults below.

  Each test starts the application with `start_broker: true` and its own `:broker` and
  `:limits` env (the same keys as `config/runtime.exs`), with a unique `client_id` and a
  unique subscribe root, so retained messages of one test do not reach another test. Test code
  publishes with the publisher user (and one time with the app user, to prove the deny).
  `lib/` has no publish code.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MqttLens.Config.Limits
  alias MqttLens.Dispatcher
  alias MqttLens.Store
  alias MqttLens.TestApp

  @moduletag :emqx
  @moduletag timeout: 300_000

  @host System.get_env("MQTT_LENS_IT_HOST", "127.0.0.1")
  @port String.to_integer(System.get_env("MQTT_LENS_IT_PORT", "1883"))
  @app_user System.get_env("MQTT_LENS_IT_APP_USER", "mqtt-lens")
  @app_password System.get_env("MQTT_LENS_IT_APP_PASSWORD", "mqtt-lens-example-only")
  @pub_user System.get_env("MQTT_LENS_IT_PUB_USER", "test-publisher")
  @pub_password System.get_env("MQTT_LENS_IT_PUB_PASSWORD", "test-publisher-example-only")

  # --- helpers ---------------------------------------------------------------------------

  defp uniq, do: System.unique_integer([:positive])

  defp root, do: "it/#{uniq()}-#{System.os_time(:millisecond)}"

  defp secrets_dir do
    dir = Path.join(System.tmp_dir!(), "mqtt-lens-it-#{uniq()}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "mqtt_password"), @app_password <> "\n")
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp broker_config(root, overrides) do
    table =
      Map.merge(
        %{
          "host" => @host,
          "port" => @port,
          "username" => @app_user,
          "client_id" => "it-lens-#{uniq()}",
          "subscribe_roots" => [root <> "/#"]
        },
        overrides
      )

    MqttLens.Config.Broker.load!(%{"broker" => table}, secrets_dir())
  end

  defp limits(overrides \\ %{}), do: Limits.load!(%{"limits" => overrides})

  # Start the application with the Broker for this test. The Broker connects to EMQX.
  defp start_app(root, broker_overrides \\ %{}, limit_overrides \\ %{}) do
    env = [
      start_broker: true,
      broker: broker_config(root, broker_overrides),
      limits: limits(limit_overrides)
    ]

    old = TestApp.restart_app(env)
    on_exit(fn -> TestApp.restore_app(old) end)

    assert is_pid(Process.whereis(MqttLens.Broker)), "the application did not start the Broker"
    :ok
  end

  defp attach_connection_events do
    id = "it-connection-#{uniq()}"
    parent = self()

    :telemetry.attach(
      id,
      [:mqtt_lens, :broker, :connection],
      fn _event, _measurements, meta, _config -> send(parent, {:connection, meta.state}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # The drop reasons of architecture/resource-safety.md ("Telemetry events"). A reason that is
  # not in the list counts as :other, so that no drop is lost from the account.
  @drop_reasons [
    :queue_full,
    :topic_too_long,
    :topic_invalid,
    :max_topics,
    :store_timeout,
    :store_down,
    :other
  ]

  # Count the app drops by reason. The result is a function that reads the counters.
  defp count_drops do
    id = "it-drops-#{uniq()}"
    counter = :counters.new(length(@drop_reasons), [:atomics])
    other = length(@drop_reasons)

    :telemetry.attach(
      id,
      [:mqtt_lens, :ingest, :dropped],
      fn _event, %{count: n}, meta, _config ->
        index = Enum.find_index(@drop_reasons, &(&1 == meta[:reason]))
        :counters.add(counter, if(index, do: index + 1, else: other), n)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    fn ->
      for {reason, i} <- Enum.with_index(@drop_reasons, 1),
          into: %{},
          do: {reason, :counters.get(counter, i)}
    end
  end

  # The emqx CLI in the container that scripts/ci/integration.sh started. The exit status has no
  # meaning: `emqx ctl broker metrics` of EMQX 6.2.2 ends with status 1 also when it prints the
  # counters. The callers check the output.
  defp emqx_ctl(args) do
    compose = ~w(compose -f deploy/docker-compose.yml exec -T emqx emqx ctl)
    {out, _status} = System.cmd("docker", compose ++ args, stderr_to_stdout: true)
    String.split(out, "\n", trim: true)
  end

  # The number of retained messages in EMQX below `root` (not $SYS, not other tests).
  defp emqx_retained(root) do
    ~w(retainer topics 1 10000000)
    |> emqx_ctl()
    |> Enum.uniq()
    |> Enum.count(&String.starts_with?(&1, root <> "/"))
  end

  # The EMQX counters `delivery.dropped` (all reasons) and `delivery.dropped.<reason>`:
  # messages that EMQX had for a subscriber and did not send.
  defp emqx_drops do
    lines = emqx_ctl(~w(broker metrics))

    drops =
      for line <- lines,
          [_, name, n] <- [Regex.run(~r/^(delivery\.dropped\S*)\s*:\s*(\d+)$/, line)],
          into: %{},
          do: {name, String.to_integer(n)}

    assert is_map_key(drops, "delivery.dropped"), "no delivery.dropped counter: #{inspect(lines)}"
    drops
  end

  # Publish 20 000 retained messages at 800 messages/s. The EMQX retainer has the default
  # `max_publish_rate = "1000/s"`: above this rate EMQX accepts a PUBLISH but does not retain
  # it (log: retain_failed_for_rate_exceeded_limit), and the publisher gets no error.
  defp publish_retained_paced(pub, root) do
    start = System.monotonic_time(:millisecond)

    for {chunk, k} <- Enum.with_index(Enum.chunk_every(1..20_000, 400)) do
      Process.sleep(max(0, start + k * 500 - System.monotonic_time(:millisecond)))
      for i <- chunk, do: :ok = publish(pub, "#{root}/burst/#{i}", "r", qos: 0, retain: true)
    end
  end

  defp client(user, password, extra) do
    opts =
      [
        host: String.to_charlist(@host),
        port: @port,
        clientid: "it-client-#{uniq()}",
        proto_ver: :v5,
        clean_start: true
      ] ++
        if(user, do: [username: user], else: []) ++
        if(password, do: [password: password], else: []) ++ extra

    {:ok, pid} = :emqtt.start_link(opts)
    Process.unlink(pid)

    on_exit(fn ->
      try do
        :emqtt.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    pid
  end

  defp publisher do
    pid = client(@pub_user, @pub_password, [])
    assert {:ok, _props} = :emqtt.connect(pid)
    pid
  end

  defp publish(pid, topic, payload, opts) do
    :emqtt.publish(pid, topic, %{}, payload, opts)
  end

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
        Process.sleep(20)
        do_wait(fun, deadline)
    end
  end

  defp wait_connected(timeout \\ 10_000), do: assert_receive({:connection, :up}, timeout)

  defp payload_of(topic) do
    case Store.last(topic) do
      nil -> nil
      entry -> entry.payload
    end
  end

  defp broker_queue do
    case Process.whereis(MqttLens.Broker) do
      nil -> 0
      pid -> pid |> Process.info(:message_queue_len) |> elem(1)
    end
  end

  # The Store and the Broker mailbox are quiet for `quiet_ms`.
  defp wait_quiet(quiet_ms, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_quiet(Store.stats(), System.monotonic_time(:millisecond), quiet_ms, deadline)
  end

  defp do_quiet(last, since, quiet_ms, deadline) do
    Process.sleep(100)
    now = System.monotonic_time(:millisecond)
    stats = Store.stats()

    cond do
      now > deadline -> stats
      stats != last or broker_queue() > 0 -> do_quiet(stats, now, quiet_ms, deadline)
      now - since >= quiet_ms -> stats
      true -> do_quiet(last, since, quiet_ms, deadline)
    end
  end

  defp batch_topics(timeout) do
    receive do
      {:mqtt_lens, :batch, items} -> Enum.map(items, &elem(&1, 0)) ++ batch_topics(timeout)
      {:mqtt_lens, :resync} -> batch_topics(timeout)
    after
      timeout -> []
    end
  end

  defp gc_binary do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    :erlang.memory(:binary)
  end

  # --- criterion 4: retained message before connect ---------------------------------------

  test "a retained message set before the Broker starts is in Store.last/1 (criterion 4)" do
    root = root()
    topic = root <> "/retained"
    pub = publisher()
    assert {:ok, _} = publish(pub, topic, "retained-value", qos: 1, retain: true)

    attach_connection_events()
    start_app(root)
    wait_connected()

    assert wait_until(fn -> payload_of(topic) == "retained-value" end)
  end

  # --- criterion 1b: restart after a Store kill ------------------------------------------

  test "after a kill of the Store the Broker connects again and the retained message is back" do
    root = root()
    topic = root <> "/restart"
    pub = publisher()
    assert {:ok, _} = publish(pub, topic, "before-kill", qos: 1, retain: true)

    attach_connection_events()
    start_app(root)
    wait_connected()
    assert wait_until(fn -> payload_of(topic) == "before-kill" end)

    broker = Process.whereis(MqttLens.Broker)
    Process.exit(Process.whereis(Store), :kill)

    assert wait_until(fn ->
             new = Process.whereis(MqttLens.Broker)
             is_pid(new) and new != broker
           end)

    assert_receive {:connection, :up}, 5_000
    assert wait_until(fn -> payload_of(topic) == "before-kill" end, 5_000)
  end

  # --- criterion 5: live message ------------------------------------------------------------

  test "a live message reaches a Dispatcher subscriber within 1 s and is in the Store" do
    root = root()
    topic = root <> "/live"
    attach_connection_events()
    start_app(root)
    wait_connected()

    :ok = Dispatcher.subscribe()
    Dispatcher.drain()

    pub = publisher()
    :ok = publish(pub, topic, "live-value", qos: 0)

    assert_receive {:mqtt_lens, :batch, items}, 1_000
    assert Enum.any?(items, fn {t, _seq} -> t == topic end)
    assert payload_of(topic) == "live-value"
  end

  # --- criterion 6: the app user cannot publish ------------------------------------------

  test "a QoS 1 publish with the app user is refused and no subscriber receives it" do
    root = root()
    topic = root <> "/denied"
    attach_connection_events()
    start_app(root)
    wait_connected()

    :ok = Dispatcher.subscribe()
    Dispatcher.drain()

    app = client(@app_user, @app_password, [])
    assert {:ok, _} = :emqtt.connect(app)
    ref = Process.monitor(app)

    result = publish(app, topic, "must-not-arrive", qos: 1)

    refused =
      case result do
        {:ok, %{reason_code: 0x87}} ->
          true

        {:error, _} ->
          true

        _ ->
          receive do
            {:DOWN, ^ref, :process, ^app, _} -> true
            {:disconnected, _code, _props} -> true
          after
            2_000 -> false
          end
      end

    assert refused, "the broker accepted the publish of the app user: #{inspect(result)}"

    refute topic in batch_topics(1_000)
    assert Store.last(topic) == nil
  end

  # --- criterion 7: no password, no connect ------------------------------------------------

  test "the app user without a password cannot connect" do
    app = client(@app_user, nil, [])

    result =
      try do
        :emqtt.connect(app)
      catch
        :exit, reason -> {:error, {:exit, reason}}
      end

    assert {:error, _reason} = result
  end

  # --- criterion 8: MQTT 3.1.1 ----------------------------------------------------------------

  test "one connect with protocol_version 3.1.1 receives a message" do
    root = root()
    topic = root <> "/v311"
    attach_connection_events()
    start_app(root, %{"protocol_version" => "3.1.1"})
    wait_connected()

    pub = publisher()
    :ok = publish(pub, topic, "v311-value", qos: 0)

    assert wait_until(fn -> payload_of(topic) == "v311-value" end)
  end

  # --- criterion 9: resource check --------------------------------------------------------

  test "20 000 unique topics with max_topics 10 000 keep 10 000 topics and a constant atom count" do
    root = root()
    attach_connection_events()
    start_app(root, %{}, %{"max_topics" => 10_000})
    wait_connected()

    pub = publisher()
    # Warm up the code paths before the atom count is read.
    :ok = publish(pub, root <> "/warmup", "w", qos: 0)
    assert wait_until(fn -> payload_of(root <> "/warmup") == "w" end)

    atoms_before = :erlang.system_info(:atom_count)

    # Floods of 500 messages; after each flood the Broker mailbox gets short again, so the
    # Store sees more than max_topics topics (the :queue_full drop is criterion 9a).
    for chunk <- Enum.chunk_every(1..20_000, 500) do
      for i <- chunk, do: :ok = publish(pub, "#{root}/flood/#{i}", "p", qos: 0)
      assert wait_until(fn -> broker_queue() < 100 end, 10_000)
    end

    stats = wait_quiet(1_000, 30_000)
    queue = broker_queue()
    atoms_after = :erlang.system_info(:atom_count)

    assert stats.topics == 10_000
    assert atoms_after - atoms_before < 100, "atom count grew by #{atoms_after - atoms_before}"
    assert queue < limits().ingest_queue_max
  end

  # --- criterion 9a: retained burst (measurement) ---------------------------------------

  test "20 000 retained messages before the Broker starts (measurement, criterion 9a)" do
    root = root()
    pub = publisher()

    publish_retained_paced(pub, root)
    # The broker handles the messages of one connection in order.
    assert {:ok, _} = publish(pub, "#{root}/burst/last", "r", qos: 1, retain: true)

    retained = emqx_retained(root)
    emqx_before = emqx_drops()
    app_drops = count_drops()
    attach_connection_events()
    start_app(root)
    wait_connected()

    # EMQX sends retained messages in batches (default limit 1 000/s, measured gap between
    # two batches 0.3 s). The end is 5 s with no change in the Store and an empty mailbox. An
    # end that comes too early cannot pass: the account below is then not complete.
    stats = wait_quiet(5_000, 120_000)
    app = app_drops.()
    emqx = Map.new(emqx_drops(), fn {name, n} -> {name, n - Map.get(emqx_before, name, 0)} end)
    app_total = app |> Map.values() |> Enum.sum()
    emqx_total = Map.fetch!(emqx, "delivery.dropped")

    IO.puts(
      "\nMEASUREMENT 9a retained burst: messages=20001 ingest_queue_max=#{limits().ingest_queue_max} " <>
        "emqx_retained=#{retained} stats_topics=#{stats.topics}\n" <>
        "  app_drops=#{app_total} #{inspect(app)}\n" <>
        "  emqx_drops=#{emqx_total} #{inspect(emqx)}"
    )

    assert retained == 20_001, "EMQX retained only #{retained} of 20001 messages"

    # A reconnect delivers the retained messages again: the account is then not exact.
    refute_received {:connection, :down}

    # A measurement for the owner: drops do not fail the test, but each message has a place.
    assert stats.topics + app.queue_full > 0
    assert stats.topics + app_total + emqx_total == retained
  end

  # --- criterion 9b: maximum packet size, MQTT 5 ----------------------------------------------

  test "MQTT 5: a 64 KiB message does not arrive, the Broker stays connected, 512 bytes arrive" do
    root = root()
    topic = root <> "/big5"
    attach_connection_events()
    start_app(root, %{"protocol_version" => "5.0"}, %{"max_payload_bytes" => 1_024})
    wait_connected()

    pub = publisher()
    big = String.duplicate("B", 65_536)
    assert {:ok, _} = publish(pub, topic, big, qos: 1)
    small = String.duplicate("s", 512)
    assert {:ok, _} = publish(pub, topic, small, qos: 1)

    assert wait_until(fn -> payload_of(topic) == small end)
    refute Enum.any?(Store.history(topic), &(&1.payload == big))
    refute_received {:connection, :down}
  end

  # --- criterion 9c: MQTT 3.1.1 packet limit -----------------------------------------------

  test "MQTT 3.1.1: a 64 KiB message is not stored, the Broker reconnects, no leak in the log" do
    root = root()
    topic = root <> "/big311"
    marker = "MARKER-9c-#{uniq()}"
    attach_connection_events()
    parent = self()

    log =
      capture_log(fn ->
        start_app(root, %{"protocol_version" => "3.1.1"}, %{"max_payload_bytes" => 1_024})
        wait_connected()

        pub = publisher()
        send(parent, {:binary_before, gc_binary()})
        big = marker <> String.duplicate("X", 65_536 - byte_size(marker))
        assert {:ok, _} = publish(pub, topic, big, qos: 1)

        assert_receive {:connection, :down}, 10_000
        # The reconnect uses the backoff (first retry up to 1 s, then up to 2 s).
        assert_receive {:connection, :up}, 15_000

        small = String.duplicate("s", 512)
        assert {:ok, _} = publish(pub, topic, small, qos: 1)
        assert wait_until(fn -> payload_of(topic) == small end)

        refute Enum.any?(Store.history(topic), &String.starts_with?(&1.payload, marker))
      end)

    assert_received {:binary_before, before}
    after_test = gc_binary()

    refute log =~ marker, "the log has a part of the 64 KiB payload"
    refute log =~ topic, "the log has the topic"
    refute log =~ String.duplicate("X", 64)
    assert after_test < before + 4 * 1_024 * 1_024
  end

  test "MQTT 3.1.1: a non-retained 64 KiB message alone leaves Store.last/1 nil" do
    root = root()
    topic = root <> "/big311-only"
    attach_connection_events()
    start_app(root, %{"protocol_version" => "3.1.1"}, %{"max_payload_bytes" => 1_024})
    wait_connected()

    pub = publisher()
    assert {:ok, _} = publish(pub, topic, String.duplicate("Y", 65_536), qos: 1)
    assert_receive {:connection, :down}, 10_000
    assert_receive {:connection, :up}, 15_000

    assert Store.last(topic) == nil
  end
end
