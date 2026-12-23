defmodule MqttLens.BrokerTest do
  @moduledoc """
  Tests of `MqttLens.Broker` (ml-mna.5, criteria 1-8, 11 and ml-mna.5.1).

  Specs: features/broker-ingest.md ("Broker connection", "Subscriptions",
  "Ingest checks"), architecture/supervision-tree.md ("Timeout and restart
  behavior", "Crash reports (T17)"), architecture/resource-safety.md
  ("Ingest byte bound", "Telemetry events"), architecture/observability.md,
  decisions/0004-emqtt-without-quic.md.

  Contract under test (the criteria do not name these, the tests fix them):

    * `MqttLens.Broker.start_link/1` takes the options `:broker` (the map of
      `MqttLens.Config.Broker.load!/2`), `:limits` (the map of
      `MqttLens.Config.Limits.load!/1`), `:store` (a module with `put/1`),
      `:dispatcher` (a module with `push/2`), `:client` (a module of the
      `MqttLens.Broker.Client` behaviour) and `:name`.
    * The behaviour `MqttLens.Broker.Client` has exactly the callbacks
      `connect/1`, `subscribe/2` and `disconnect/1` (see
      `MqttLens.FakeMqttClient` for the types). The emqtt adapter is
      `MqttLens.Broker.Client.Emqtt`.
    * The connect options are a keyword list. The `Broker` gives them to
      `client.connect/1`.
    * TLS (criterion 11) uses the emqtt option names: with `tls = true` the
      connect options have `ssl: true` and `ssl_opts` (a keyword list with
      `versions`, `verify`, `server_name_indication`,
      `customize_hostname_check` and `cacerts` or `cacertfile`). With
      `tls = false` they have no `:ssl_opts` key and `:ssl` is absent or
      `false`.
    * The `Broker` gets the emqtt messages `{:publish, msg}` and
      `{:disconnected, reason_code, properties}`, and the exit of the linked
      client process.
    * `MqttLens.Broker.backoff(attempt)` returns the reconnect delay in ms with
      full jitter: a random integer in `0..min(60_000, 1_000 * 2 ** attempt)`.
      Attempt 0 is the first retry.
    * The `Broker` catches only the exits of `store.put/1`. An exception in
      `store.put/1` is not caught, so a raising store stub crashes the
      `Broker` (criterion 7a).
    * A log event of the `Broker` has its event name in the metadata key
      `:event` or in the text. `broker_disconnected` has its reason atom in
      the metadata key `:reason` or as a word in the text.

  The tests are not async: `Store`, `Dispatcher`, `Broker` and the fake client
  control use registered names, and some tests change the logger level.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MqttLens.Broker
  alias MqttLens.Broker.Client
  alias MqttLens.Config.Limits
  alias MqttLens.Dispatcher
  alias MqttLens.FakeMqttClient
  alias MqttLens.Store

  @name MqttLens.Broker
  @probe MqttLens.BrokerTest.Probe
  @dropped [:mqtt_lens, :ingest, :dropped]
  @connection [:mqtt_lens, :broker, :connection]

  @password "pw-Secret-9f3a1c7e-BROKER"
  @username "lens-user-4b1d"
  @host "broker-host-77c2.example.org"
  @client_id "lens-client-5e0a"

  @mib 1_048_576

  @reasons [
    :normal,
    :closed,
    :timeout,
    :econnrefused,
    :nxdomain,
    :tls_error,
    :frame_too_large,
    :frame_parse_error,
    :not_authorized,
    :subscribe_denied,
    :other
  ]

  # --- config helpers ----------------------------------------------------------

  defp broker_config(overrides \\ %{}) do
    overrides = Map.new(overrides)
    anonymous = Map.get(overrides, :anonymous, false)

    base = %{
      host: @host,
      port: 1883,
      tls: false,
      ca_file: nil,
      anonymous: anonymous,
      username: if(anonymous, do: nil, else: @username),
      password: if(anonymous, do: nil, else: fn -> @password end),
      protocol_version: "5.0",
      client_id: @client_id,
      subscribe_roots: ["#"]
    }

    Map.merge(base, overrides)
  end

  defp limits(overrides \\ %{}) do
    Limits.load!(%{"limits" => Map.new(overrides, fn {k, v} -> {Atom.to_string(k), v} end)})
  end

  # --- process helpers -----------------------------------------------------------

  setup do
    Process.register(self(), @probe)
    start_supervised!({FakeMqttClient, test_pid: self()})
    :ok
  end

  defp start_store(limits \\ limits()) do
    opts =
      limits
      |> Map.take([:byte_budget, :max_payload_bytes, :max_topics, :max_topic_bytes])
      |> Map.to_list()
      |> Keyword.put(:history_per_topic, limits.history_per_topic)

    start_supervised!({Store, opts})
  end

  defp start_dispatcher(interval \\ 50) do
    start_supervised!({Dispatcher, batch_interval_ms: interval, batch_max: 500})
  end

  defp start_stack(limits \\ limits()) do
    store = start_store(limits)
    dispatcher = start_dispatcher()
    {store, dispatcher}
  end

  defp start_broker(opts \\ []) do
    args =
      Keyword.merge(
        [
          broker: broker_config(),
          limits: limits(),
          store: Store,
          dispatcher: Dispatcher,
          client: FakeMqttClient,
          name: @name
        ],
        opts
      )

    start_supervised!(Supervisor.child_spec({Broker, args}, restart: :temporary))
  end

  # Wait for one successful connect and its subscribe, then wait until the
  # Broker has handled the subscribe result.
  defp await_connected(broker, timeout \\ 2_000) do
    assert_receive {:fake_mqtt, :connect, client, opts} when is_pid(client), timeout
    assert_receive {:fake_mqtt, :subscribe, ^client, _topics}, timeout
    sync(broker)
    {client, opts}
  end

  defp start_connected(opts \\ []) do
    broker = start_broker(opts)
    {client, connect_opts} = await_connected(broker)
    %{broker: broker, client: client, opts: connect_opts}
  end

  # A :sys call is handled after all messages that are already in the mailbox.
  defp sync(pid), do: _ = :sys.get_state(pid, 30_000)

  defp queue_len(pid) do
    {:message_queue_len, n} = Process.info(pid, :message_queue_len)
    n
  end

  defp wait_until(fun, timeout, step \\ 10) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline, step)
  end

  defp do_wait_until(fun, deadline, step) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(step)
        do_wait_until(fun, deadline, step)
    end
  end

  defp gc_all do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    :ok
  end

  defp binary_memory do
    gc_all()
    gc_all()
    :erlang.memory(:binary)
  end

  defp flush_mailbox do
    receive do
      _ -> flush_mailbox()
    after
      0 -> :ok
    end
  end

  # --- telemetry helpers -----------------------------------------------------------

  def handle_telemetry(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry, event, measurements, metadata})
  end

  defp attach_telemetry(events) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_telemetry/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  # All dropped events now in the mailbox: %{reason => sum of count}.
  defp dropped_counts(acc \\ %{}) do
    receive do
      {:telemetry, @dropped, %{count: n}, %{reason: reason}} ->
        dropped_counts(Map.update(acc, reason, n, &(&1 + n)))
    after
      0 -> acc
    end
  end

  # --- dispatcher helpers -----------------------------------------------------------

  # All batch items that arrive in `window` ms.
  defp batch_items(window) do
    deadline = System.monotonic_time(:millisecond) + window
    do_batch_items(deadline, [])
  end

  defp do_batch_items(deadline, acc) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:mqtt_lens, :batch, items} -> do_batch_items(deadline, acc ++ items)
      {:mqtt_lens, :resync} -> do_batch_items(deadline, acc)
    after
      left -> acc
    end
  end

  # --- log helpers -----------------------------------------------------------

  defp debug_logs(_context) do
    old = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: old) end)
    :ok
  end

  defp attach_log_probe(_context) do
    id = :mqtt_lens_broker_test_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
    :ok
  end

  defp probe_events(acc \\ []) do
    receive do
      {:log_probe, event} -> probe_events([event | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)

  defp event_text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  defp event_text(%{msg: {format, args}}) do
    format |> :io_lib.format(args) |> IO.chardata_to_string()
  rescue
    _ -> inspect({format, args}, limit: :infinity)
  end

  # Text, message and metadata of one event, for the secret checks.
  defp event_dump(event) do
    event_text(event) <>
      inspect(event.msg, limit: :infinity, printable_limit: :infinity) <>
      inspect(event.meta, limit: :infinity, printable_limit: :infinity)
  end

  defp event?(event, name) do
    Map.get(event.meta, :event) == name or event_text(event) =~ Atom.to_string(name)
  end

  defp events_named(events, name), do: Enum.filter(events, &event?(&1, name))

  defp reasons_of(event) do
    case Map.fetch(event.meta, :reason) do
      {:ok, reason} ->
        [reason]

      :error ->
        text = event_text(event)
        for r <- @reasons, text =~ ~r/(?<![A-Za-z_])#{r}(?![A-Za-z_])/, do: r
    end
  end

  defp refute_in(text, forbidden) do
    for f <- forbidden do
      refute String.contains?(text, f), "found #{inspect(f)} in: #{String.slice(text, 0, 2_000)}"
    end
  end

  # --- criterion 1: one Store entry and one Dispatcher item ------------------------

  describe "criterion 1: a PUBLISH that passes the checks" do
    test "gives one Store entry and one Dispatcher item with the same seq" do
      start_stack()
      :ok = Dispatcher.subscribe()
      %{client: client} = start_connected()

      topic = "c1/plant/line-1/temp"
      :ok = FakeMqttClient.publish(client, topic, "21.5", retain: true, qos: 0)

      assert wait_until(fn -> Store.history(topic) != [] end, 2_000)
      assert [entry] = Store.history(topic)
      assert entry.payload == "21.5"
      assert entry.retain == true
      assert entry.qos == 0

      items = batch_items(400)
      assert [{^topic, seq}] = Enum.filter(items, fn {t, _} -> t == topic end)
      assert seq == entry.seq
    end

    test "a retained message with an empty payload is stored with an empty payload" do
      start_stack()
      %{client: client} = start_connected()

      :ok = FakeMqttClient.publish(client, "c1/empty", "", retain: true)

      assert wait_until(fn -> Store.last("c1/empty") != nil end, 2_000)
      assert %{payload: "", retain: true} = Store.last("c1/empty")
    end
  end

  # --- criterion 2: topic checks --------------------------------------------------

  describe "criterion 2: topic checks" do
    test "bad topics are dropped with the right reason and no Store call" do
      start_stack()
      attach_telemetry([@dropped])
      max = limits().max_topic_bytes
      %{broker: broker, client: client} = start_connected(store: __MODULE__.RecordingStore)

      cases = [
        {String.duplicate("a", max + 1), :topic_too_long},
        {<<"bad/", 0xFF, 0xFE>>, :topic_invalid},
        {<<"nul/a", 0, "b">>, :topic_invalid},
        {"plus/+/x", :topic_invalid},
        {"hash/#", :topic_invalid},
        {"", :topic_invalid}
      ]

      for {topic, reason} <- cases do
        :ok = FakeMqttClient.publish(client, topic, "payload")
        sync(broker)

        assert_receive {:telemetry, @dropped, %{count: 1}, %{reason: ^reason}}, 1_000
        refute_received {:store_put, _}, "the Store was called for #{inspect(topic)}"
      end

      # A topic of exactly max_topic_bytes passes.
      ok_topic = String.duplicate("b", max)
      :ok = FakeMqttClient.publish(client, ok_topic, "payload")
      assert_receive {:store_put, ^ok_topic}, 2_000
      refute_received {:telemetry, @dropped, _, _}
    end
  end

  # --- criterion 3: queue limit and ingest byte bound -------------------------------

  defp flood_topic(i), do: "flood/" <> String.duplicate("t", 80) <> "/" <> Integer.to_string(i)

  # Fill the Broker mailbox with `total` PUBLISH messages while the Broker
  # waits in its first put/1 call. Then let the put continue and wait for the
  # drain.
  #
  # `store` is the Store pid or `:gate`:
  #
  #   * Store pid: the Store is suspended, so the first put/1 waits for the
  #     Store. The put timeout (1 s) limits this wait, so use it only for
  #     small payloads that the fake client sends fast.
  #   * `:gate`: the Broker must use `GatedStore`. Its first put/1 blocks with
  #     no timeout until the test opens the gate, so the result does not
  #     depend on the host speed (the fake client can need more than 1 s to
  #     send 999 packets of 256 KiB).
  defp flood(%{broker: broker, client: client}, store, total, payload) do
    hold_first_put(store, broker, fn ->
      :ok = FakeMqttClient.publish(client, flood_topic(0), payload)
    end)

    :ok = FakeMqttClient.publish_many(client, total - 1, fn i -> {flood_topic(i), payload} end)
    assert queue_len(broker) >= total - 101, "the PUBLISH messages are not in the mailbox"

    release_first_put(store, broker)

    assert wait_until(fn -> queue_len(broker) < 100 end, 3_000, 1),
           "the mailbox did not go below 100 after the Store resumed"

    # It does not stay above the limit.
    for _ <- 1..20 do
      assert queue_len(broker) < 100
      Process.sleep(10)
    end

    assert wait_until(fn -> queue_len(broker) == 0 end, 5_000)
    sync(broker)
    # The Dispatcher broadcasts the last batch.
    Process.sleep(200)

    counts = dropped_counts()
    stored = Store.stats().entries

    assert Map.get(counts, :queue_full, 0) >= total - 100 - 50,
           "too few :queue_full drops: #{inspect(counts)}, stored #{stored}"

    assert stored + Enum.sum(Map.values(counts)) == total,
           "stored #{stored} + dropped #{inspect(counts)} is not #{total}"
  end

  # The first message makes the Broker wait in put/1.
  defp hold_first_put(:gate, broker, publish_first) do
    publish_first.()
    assert_receive {:gated_put, ^broker}, 2_000
  end

  defp hold_first_put(store, _broker, publish_first) do
    :sys.suspend(store)
    publish_first.()
    assert wait_until(fn -> queue_len(store) >= 1 end, 500, 1)
  end

  defp release_first_put(:gate, broker), do: send(broker, {__MODULE__.GatedStore, :open})
  defp release_first_put(store, _broker), do: :sys.resume(store)

  describe "criterion 3: queue limit" do
    test "1 000 small PUBLISH messages with ingest_queue_max 100 are dropped with :queue_full" do
      lim = limits(ingest_queue_max: 100)
      {store, _} = start_stack(lim)
      attach_telemetry([@dropped])
      ctx = start_connected(limits: lim)

      flood(ctx, store, 1_000, "small")
    end

    test "1 000 PUBLISH messages with 256 KiB payloads stay in the ingest byte bound" do
      lim = limits(ingest_queue_max: 100)
      {_store, _} = start_stack(lim)
      attach_telemetry([@dropped])
      ctx = start_connected(limits: lim, store: __MODULE__.GatedStore)

      before = binary_memory()
      flood(ctx, :gate, 1_000, 262_144)
      flush_mailbox()
      after_drain = binary_memory()

      bound = 100 * lim.max_packet_bytes + 4 * @mib

      assert after_drain - before <= bound,
             "binary memory grew by #{after_drain - before} bytes, bound #{bound}"
    end

    test "256 KiB payloads with a Dispatcher subscriber that does not read: topics are copies" do
      lim = limits(ingest_queue_max: 100)
      {_store, _} = start_stack(lim)
      attach_telemetry([@dropped])
      ctx = start_connected(limits: lim, store: __MODULE__.GatedStore)

      test_pid = self()

      subscriber =
        spawn_link(fn ->
          :ok = Dispatcher.subscribe()
          send(test_pid, {:subscribed, self()})

          receive do
            {:report, from} ->
              {:messages, messages} = Process.info(self(), :messages)

              sizes =
                for {:mqtt_lens, :batch, items} <- messages, {t, _seq} <- items do
                  {byte_size(t), :binary.referenced_byte_size(t)}
                end

              send(from, {:sizes, sizes})
          end
        end)

      assert_receive {:subscribed, ^subscriber}, 1_000

      before = binary_memory()
      flood(ctx, :gate, 1_000, 262_144)
      flush_mailbox()
      after_drain = binary_memory()

      bound = Store.stats().bytes + 100 * lim.max_packet_bytes + 4 * @mib

      assert after_drain - before <= bound,
             "binary memory grew by #{after_drain - before} bytes, bound #{bound}"

      send(subscriber, {:report, self()})
      assert_receive {:sizes, sizes}, 5_000
      assert sizes != [], "the subscriber got no batch item"

      for {size, referenced} <- sizes do
        assert referenced == size,
               "a batch topic of #{size} bytes refers to a binary of #{referenced} bytes"
      end
    end
  end

  # --- criterion 3a: maximum packet size --------------------------------------------

  # A PUBLISH frame (QoS 0) with the given remaining length.
  defp publish_frame(remaining, version) do
    topic = "t/max"
    props = if version == 5, do: <<0>>, else: <<>>
    payload_size = remaining - 2 - byte_size(topic) - byte_size(props)
    body = <<byte_size(topic)::16, topic::binary, props::binary>>
    <<0x30, varint(remaining)::binary, body::binary, :binary.copy("p", payload_size)::binary>>
  end

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, rem(n, 128)::7, varint(div(n, 128))::binary>>

  describe "criterion 3a: maximum packet size" do
    for version <- ["5.0", "3.1.1"] do
      test "connect options have properties with :\"Maximum-Packet-Size\" (#{version})" do
        start_stack()
        %{opts: opts} = start_connected(broker: broker_config(protocol_version: unquote(version)))

        assert %{} = props = Keyword.fetch!(opts, :properties)
        assert Map.fetch!(props, :"Maximum-Packet-Size") == 264_192
      end

      test "Maximum-Packet-Size follows the limits (#{version})" do
        lim = limits(max_payload_bytes: 65_536, max_topic_bytes: 512)
        start_stack(lim)

        %{opts: opts} =
          start_connected(
            broker: broker_config(protocol_version: unquote(version)),
            limits: lim
          )

        assert Keyword.fetch!(opts, :properties)[:"Maximum-Packet-Size"] ==
                 65_536 + 512 + 1_024
      end
    end

    test "the emqtt parser with the adapter value rejects value + 1 and parses value" do
      start_stack()
      %{opts: opts} = start_connected()
      value = Keyword.fetch!(opts, :properties)[:"Maximum-Packet-Size"]
      assert value == 264_192

      for v <- [4, 5] do
        state = :emqtt_frame.initial_parse_state(%{max_size: value, version: v})

        assert {:ok, _packet, "", _state} = :emqtt_frame.parse(publish_frame(value, v), state)

        assert catch_error(:emqtt_frame.parse(publish_frame(value + 1, v), state)) ==
                 :frame_too_large
      end
    end
  end

  # --- criterion 3b: Store call failure -------------------------------------------

  describe "criterion 3b: Store call failure" do
    test "a Store suspended longer than 1 000 ms gives :store_timeout, no push, no reconnect" do
      {store, _} = start_stack()
      attach_telemetry([@dropped])
      :ok = Dispatcher.subscribe()
      %{broker: broker, client: client} = start_connected()

      :sys.suspend(store)
      :ok = FakeMqttClient.publish(client, "c3b/late", "late-payload")

      assert_receive {:telemetry, @dropped, %{count: 1}, %{reason: :store_timeout}}, 2_500
      :sys.resume(store)

      # The Broker did not push the message to the Dispatcher.
      refute Enum.any?(batch_items(300), fn {t, _} -> t == "c3b/late" end)

      assert Process.alive?(broker)
      assert Process.whereis(@name) == broker
      refute_received {:fake_mqtt, :connect, _, _}
      refute_received {:fake_mqtt, :disconnect, _}

      # The next PUBLISH is handled.
      :ok = FakeMqttClient.publish(client, "c3b/next", "next-payload")
      assert wait_until(fn -> Store.last("c3b/next") != nil end, 2_000)
      assert Enum.any?(batch_items(300), fn {t, _} -> t == "c3b/next" end)
      refute_received {:fake_mqtt, :connect, _, _}
    end

    test "a stopped Store gives :store_down; the Broker stays and handles the next PUBLISH" do
      start_stack()
      attach_telemetry([@dropped])
      %{broker: broker, client: client} = start_connected()

      :ok = stop_supervised(Store)
      :ok = FakeMqttClient.publish(client, "c3b/down", "down-payload")

      assert_receive {:telemetry, @dropped, %{count: 1}, %{reason: :store_down}}, 2_000
      assert Process.alive?(broker)
      refute_received {:fake_mqtt, :connect, _, _}
      refute_received {:fake_mqtt, :disconnect, _}

      start_store()
      :ok = FakeMqttClient.publish(client, "c3b/back", "back-payload")
      assert wait_until(fn -> Store.last("c3b/back") != nil end, 2_000)
      assert Process.whereis(@name) == broker
      refute_received {:fake_mqtt, :connect, _, _}
    end
  end

  # --- criterion 4: reconnect and backoff -------------------------------------------

  describe "criterion 4: backoff function" do
    test "the cap is 1 s doubling to 60 s, with full jitter" do
      for attempt <- [0, 1, 2, 3, 4, 5, 6, 7, 10, 50, 1_000] do
        cap = min(60_000, 1_000 * 2 ** min(attempt, 20))
        samples = for _ <- 1..2_000, do: Broker.backoff(attempt)

        assert Enum.all?(samples, &(is_integer(&1) and &1 >= 0 and &1 <= cap)),
               "attempt #{attempt}: a delay is outside 0..#{cap}"

        assert Enum.max(samples) >= 0.9 * cap, "attempt #{attempt}: no delay near the cap #{cap}"
        assert length(Enum.uniq(samples)) > 10, "attempt #{attempt}: no jitter"

        mean = Enum.sum(samples) / length(samples)

        assert mean >= 0.4 * cap and mean <= 0.6 * cap,
               "attempt #{attempt}: mean #{mean} is not near #{cap / 2} (full jitter)"
      end
    end
  end

  describe "criterion 4: reconnect" do
    test "after a broker DISCONNECT the Broker connects and subscribes again, one time" do
      start_stack()
      attach_telemetry([@connection])
      %{client: client} = start_connected()
      assert_receive {:telemetry, @connection, _, %{state: :up}}, 1_000

      :ok = FakeMqttClient.server_disconnect(client, 0x8B)
      assert_receive {:telemetry, @connection, _, %{state: :down}}, 1_000

      # The first retry of this Broker: attempt 0, at most 1 s.
      assert_receive {:fake_mqtt, :connect, client2, _opts}, 1_500
      assert is_pid(client2) and client2 != client
      assert_receive {:fake_mqtt, :subscribe, ^client2, _}, 1_000

      # Only one new client for one disconnect.
      refute_receive {:fake_mqtt, :connect, _, _}, 1_200
    end

    test "after the client process exits the Broker connects again" do
      start_stack()
      %{client: client} = start_connected()

      capture_log(fn ->
        :ok = FakeMqttClient.exit_client(client, {:shutdown, :tcp_closed})
        assert_receive {:fake_mqtt, :connect, client2, _}, 1_500
        assert is_pid(client2) and client2 != client
        assert_receive {:fake_mqtt, :subscribe, ^client2, _}, 1_000
      end)
    end

    # ml-y05.33: only 60 s of a stable connection reset the delay (broker_backoff_test.exs).
    test "the delay does not reset directly after a connect and a subscribe that succeed" do
      start_stack()

      # Two failed connects: attempts 0 and 1 (at most 1 s + 2 s).
      FakeMqttClient.push_connect_results([{:error, :econnrefused}, {:error, :econnrefused}])

      capture_log(fn ->
        broker = start_broker()
        assert_receive {:fake_mqtt, :connect, nil, _}, 1_000
        assert_receive {:fake_mqtt, :connect, nil, _}, 1_500
        {client, _} = await_connected(broker, 3_000)

        # The trace shows the range of each random delay (the limit + 1).
        session = :trace.session_create(:broker_test, self(), [])
        1 = :trace.function(session, {:rand, :uniform, 1}, true, [:global])
        1 = :trace.process(session, broker, true, [:call])

        # With no reset the next delays have caps of 4 s, 8 s and 16 s.
        Enum.reduce([4_001, 8_001, 16_001], client, fn range, current ->
          :ok = FakeMqttClient.server_disconnect(current, 0x8B)
          assert_receive {:trace, ^broker, :call, {:rand, :uniform, [^range]}}, 1_000
          # Do not wait for the real delay.
          send(broker, :reconnect)
          {next, _} = await_connected(broker)
          assert next != current
          next
        end)

        :trace.session_destroy(session)
      end)
    end
  end

  # --- criterion 5: subscribe --------------------------------------------------------

  # All subscribe calls for one client in a short window, as {root, qos}.
  defp subscribed_topics(client) do
    assert_receive {:fake_mqtt, :subscribe, ^client, first}, 2_000
    more_topics(client, first)
  end

  defp more_topics(client, acc) do
    receive do
      {:fake_mqtt, :subscribe, ^client, topics} -> more_topics(client, acc ++ topics)
    after
      200 -> acc
    end
  end

  defp qos_of({_root, qos}) when is_integer(qos), do: qos
  defp qos_of({_root, opts}) when is_list(opts), do: Keyword.fetch!(opts, :qos)

  describe "criterion 5: subscribe" do
    @roots ["plant/#", "fleet/+/gps", "$SYS/#"]

    test "each root with QoS 0 after each connect" do
      start_stack()
      broker = start_broker(broker: broker_config(subscribe_roots: @roots))

      assert_receive {:fake_mqtt, :connect, client, _} when is_pid(client), 2_000
      topics = subscribed_topics(client)
      assert topics |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort(@roots)
      assert Enum.all?(topics, &(qos_of(&1) == 0))

      sync(broker)
      :ok = FakeMqttClient.server_disconnect(client, 0x8B)

      assert_receive {:fake_mqtt, :connect, client2, _} when is_pid(client2), 1_500
      topics2 = subscribed_topics(client2)
      assert topics2 |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort(@roots)
      assert Enum.all?(topics2, &(qos_of(&1) == 0))
    end

    @tag :capture_log
    test "one refused root logs broker_subscribe_denied and keeps the others" do
      debug_logs(%{})
      attach_log_probe(%{})
      start_stack()
      FakeMqttClient.set_suback(%{"fleet/+/gps" => 0x80})

      broker = start_broker(broker: broker_config(subscribe_roots: @roots))
      assert_receive {:fake_mqtt, :connect, client, _} when is_pid(client), 2_000
      _ = subscribed_topics(client)
      sync(broker)

      refute_receive {:fake_mqtt, :disconnect, _}, 500
      refute_received {:fake_mqtt, :connect, _, _}

      denied = events_named(probe_events(), :broker_subscribe_denied)
      assert [event] = denied
      assert event_dump(event) =~ "fleet/+/gps"
      refute event_dump(event) =~ "plant/#"

      :ok = FakeMqttClient.publish(client, "plant/line-1", "still here")
      assert wait_until(fn -> Store.last("plant/line-1") != nil end, 2_000)
    end

    @tag :capture_log
    test "all roots refused gives a disconnect and a reconnect" do
      start_stack()
      FakeMqttClient.set_suback(%{"plant/#" => 0x87, "fleet/+/gps" => 0x80, "$SYS/#" => 0x80})

      start_broker(broker: broker_config(subscribe_roots: @roots))
      assert_receive {:fake_mqtt, :connect, client, _} when is_pid(client), 2_000
      assert_receive {:fake_mqtt, :disconnect, ^client}, 2_000

      assert_receive {:fake_mqtt, :connect, client2, _} when is_pid(client2), 3_000
      assert client2 != client
    end
  end

  # --- criterion 6: no publish, no Will, no reconnect option ---------------------------

  defp broker_sources do
    files =
      ["lib/mqtt_lens/broker.ex" | Path.wildcard("lib/mqtt_lens/broker/**/*.ex")]
      |> Enum.filter(&File.regular?/1)

    assert "lib/mqtt_lens/broker.ex" in files
    assert "lib/mqtt_lens/broker/client.ex" in files
    Enum.map(files, &{&1, File.read!(&1)})
  end

  describe "criterion 6: subscribe-only client" do
    test "the behaviour has only connect, subscribe and disconnect callbacks" do
      assert Code.ensure_loaded?(Client)

      assert Client.behaviour_info(:callbacks) |> Enum.sort() ==
               [connect: 1, disconnect: 1, subscribe: 2]

      functions = Client.__info__(:functions)
      refute Enum.any?(functions, fn {name, _} -> Atom.to_string(name) =~ "publish" end)
    end

    test "the emqtt adapter implements the behaviour and defines no publish function" do
      adapter = Client.Emqtt
      assert Code.ensure_loaded?(adapter)

      behaviours = adapter.module_info(:attributes) |> Keyword.get_values(:behaviour)
      assert Client in List.flatten(behaviours)

      for {name, arity} <- [connect: 1, subscribe: 2, disconnect: 1] do
        assert function_exported?(adapter, name, arity)
      end

      functions = adapter.__info__(:functions)
      refute Enum.any?(functions, fn {name, _} -> Atom.to_string(name) =~ "publish" end)
    end

    test "the broker sources have no emqtt publish call and no will_ option" do
      for {path, source} <- broker_sources() do
        refute source =~ ~r/:emqtt\s*\.\s*publish|emqtt:publish/, "#{path} calls emqtt publish"
        refute source =~ "will_", "#{path} contains will_"
      end
    end

    for version <- ["5.0", "3.1.1"] do
      test "connect options have no will_ key and no reconnect key (#{version})" do
        start_stack()
        %{opts: opts} = start_connected(broker: broker_config(protocol_version: unquote(version)))

        assert Keyword.keyword?(opts)
        refute Enum.any?(Keyword.keys(opts), &String.starts_with?(Atom.to_string(&1), "will_"))
        refute Keyword.has_key?(opts, :reconnect)
      end
    end
  end

  # --- criterion 6a: credentials ----------------------------------------------------

  describe "criterion 6a: credentials" do
    for version <- ["5.0", "3.1.1"] do
      test "anonymous = true gives no :username key and no :password key (#{version})" do
        start_stack()

        %{opts: opts} =
          start_connected(
            broker: broker_config(anonymous: true, protocol_version: unquote(version))
          )

        refute Keyword.has_key?(opts, :username)
        refute Keyword.has_key?(opts, :password)
      end

      test "anonymous = false gives :username and :password as a 0-arity function (#{version})" do
        start_stack()

        %{opts: opts} =
          start_connected(
            broker: broker_config(anonymous: false, protocol_version: unquote(version))
          )

        assert Keyword.fetch!(opts, :username) == @username
        password = Keyword.fetch!(opts, :password)
        assert is_function(password, 0)
        assert password.() == @password
      end
    end
  end

  # --- criterion 7: password not in logs or state ----------------------------------------

  describe "criterion 7: password" do
    setup [:debug_logs, :attach_log_probe]

    test "the password is in no log line and not in inspect/1 of the state" do
      start_stack()
      FakeMqttClient.set_suback(%{"fleet/+/gps" => 0x80})

      log =
        capture_log(fn ->
          broker =
            start_broker(broker: broker_config(subscribe_roots: ["plant/#", "fleet/+/gps"]))

          {client, _} = await_connected(broker)
          :ok = FakeMqttClient.publish(client, "plant/x", "1")
          sync(broker)

          refute inspect(:sys.get_state(broker), limit: :infinity, printable_limit: :infinity) =~
                   @password

          :ok = FakeMqttClient.server_disconnect(client, 0x87)
          {client2, _} = await_connected(broker)
          :ok = FakeMqttClient.exit_client(client2, {:shutdown, :tcp_closed})
          Process.sleep(100)
        end)

      events = probe_events()
      assert events_named(events, :broker_disconnected) != []
      refute log =~ @password

      for event <- events, do: refute_in(event_dump(event), [@password])
    end
  end

  # --- criterion 7a: crash report ------------------------------------------------------

  @crash_topic "crash/topic-6d2e0b/secret-room"
  @crash_payload "crash-payload-0c9f4a-PRIVATE"

  defp publish_msg do
    %{
      qos: 0,
      dup: false,
      retain: false,
      packet_id: :undefined,
      topic: @crash_topic,
      properties: %{},
      payload: @crash_payload,
      via: :default,
      client_pid: self()
    }
  end

  describe "criterion 7a: crash report" do
    test "a crash while handling {:publish, msg} logs the crash line and no secrets" do
      start_stack()
      %{broker: broker, client: client} = start_connected(store: __MODULE__.RaisingStore)
      ref = Process.monitor(broker)

      log =
        capture_log(fn ->
          :ok = FakeMqttClient.publish(client, @crash_topic, @crash_payload)
          assert_receive {:DOWN, ^ref, :process, ^broker, _reason}, 2_000
          Process.sleep(100)
        end)

      assert log =~ "terminating"
      refute_in(log, [@crash_topic, @crash_payload, @password])
    end

    test ":sys.get_status/1 of a connected Broker has no topic, payload, password or config" do
      start_stack()
      %{broker: broker, client: client} = start_connected()

      :ok = FakeMqttClient.publish(client, @crash_topic, @crash_payload)
      assert wait_until(fn -> Store.last(@crash_topic) != nil end, 2_000)

      status = inspect(:sys.get_status(broker), limit: :infinity, printable_limit: :infinity)
      refute_in(status, [@crash_topic, @crash_payload, @password, @username, @host])
    end

    test "format_status/1 does not raise for a state that is not the Broker struct" do
      for state <- [nil, :garbage, %{}, %{topic: @crash_topic}, {:state, @crash_payload}] do
        status = %{
          state: state,
          message: {:publish, publish_msg()},
          reason: :normal,
          log: [],
          name: @name
        }

        result = Broker.format_status(status)
        assert is_map(result)

        refute_in(inspect(result, limit: :infinity, printable_limit: :infinity), [
          @crash_topic,
          @crash_payload
        ])
      end
    end

    test "format_status/1 reduces the message, the reason and the log" do
      args = [{:publish, publish_msg()}, %{password: fn -> @password end}]

      reason =
        {%FunctionClauseError{module: Broker, function: :handle_info, arity: 2, args: args},
         [
           {Broker, :handle_info, args, [file: ~c"lib/mqtt_lens/broker.ex", line: 1]},
           {:gen_server, :try_handle_info, 3, [file: ~c"gen_server.erl", line: 1]}
         ]}

      status = %{
        state: nil,
        message: {:publish, publish_msg()},
        reason: reason,
        log: [{:in, {:publish, publish_msg()}}],
        name: @name
      }

      result = Broker.format_status(status)

      assert result.message ==
               {:publish,
                %{topic_bytes: byte_size(@crash_topic), payload_bytes: byte_size(@crash_payload)}}

      assert Map.get(result, :log, []) == []

      refute_in(inspect(result, limit: :infinity, printable_limit: :infinity), [
        @crash_topic,
        @crash_payload,
        @password
      ])

      unknown = Broker.format_status(%{status | message: {:something, @crash_topic}})
      assert unknown.message == :redacted
    end
  end

  # --- criterion 7b: reduced reasons ------------------------------------------------

  @exit_topic "exit/topic-3a7c91/hidden"
  @exit_payload "exit-payload-e41b2d-HIDDEN"
  @exit_bytes "BYTES-" <> @exit_topic <> "-" <> @exit_payload

  describe "criterion 7b: reduced reasons" do
    setup [:debug_logs, :attach_log_probe]

    test "a client exit with packet data logs broker_disconnected with one reason atom" do
      start_stack()
      %{client: client} = start_connected()
      _ = probe_events()

      log =
        capture_log(fn ->
          reason = {:frame_parse_error, {:function_clause, [@exit_bytes, @exit_topic]}}
          :ok = FakeMqttClient.exit_client(client, reason)
          assert_receive {:fake_mqtt, :connect, _, _}, 1_500
          Process.sleep(100)
        end)

      events = probe_events()
      assert [event | _] = events_named(events, :broker_disconnected)
      assert [reason] = reasons_of(event)
      assert reason in [:frame_parse_error, :other]

      refute_in(log, [@exit_topic, @exit_payload, @exit_bytes])
      for e <- events, do: refute_in(event_dump(e), [@exit_topic, @exit_payload, @exit_bytes])
    end

    # ml-mna.5.3: emqtt stops with {shutdown, {frame_parse_error, frame_too_large}} when
    # emqtt_frame raises frame_too_large (the max_packet_bytes limit).
    test "a parser frame_too_large exit logs broker_disconnected with :frame_too_large" do
      start_stack()
      %{client: client} = start_connected()
      _ = probe_events()

      _log =
        capture_log(fn ->
          reason = {:shutdown, {:frame_parse_error, :frame_too_large}}
          :ok = FakeMqttClient.exit_client(client, reason)
          assert_receive {:fake_mqtt, :connect, _, _}, 1_500
          Process.sleep(100)
        end)

      events = probe_events()
      assert [event | _] = events_named(events, :broker_disconnected)
      assert reasons_of(event) == [:frame_too_large]
    end

    test "a broker DISCONNECT logs the reason atom and the reason code, no properties" do
      start_stack()
      %{client: client} = start_connected()
      _ = probe_events()

      log =
        capture_log(fn ->
          props = %{"Reason-String": @exit_topic, "User-Property": [{"k", @exit_payload}]}
          :ok = FakeMqttClient.server_disconnect(client, 0x87, props)
          assert_receive {:fake_mqtt, :connect, _, _}, 1_500
          Process.sleep(100)
        end)

      events = probe_events()
      assert [event | _] = events_named(events, :broker_disconnected)
      assert [reason] = reasons_of(event)
      assert reason in @reasons
      assert Map.get(event.meta, :reason_code) == 0x87 or event_text(event) =~ "135"

      refute_in(log, [@exit_topic, @exit_payload])
      for e <- events, do: refute_in(event_dump(e), [@exit_topic, @exit_payload])
    end

    test "a Store timeout puts no part of the put/1 exit term in the log or telemetry" do
      {store, _} = start_stack()
      attach_telemetry([@dropped])
      %{client: client} = start_connected()
      _ = probe_events()

      log =
        capture_log(fn ->
          :sys.suspend(store)
          :ok = FakeMqttClient.publish(client, @exit_topic, @exit_payload)
          assert_receive {:telemetry, @dropped, measurements, metadata}, 2_500
          :sys.resume(store)
          send(self(), {:dropped_event, measurements, metadata})
          Process.sleep(100)
        end)

      assert_received {:dropped_event, measurements, metadata}
      assert metadata.reason == :store_timeout
      assert Enum.all?(Map.values(metadata), &is_atom/1)

      refute_in(inspect({measurements, metadata}, limit: :infinity), [@exit_topic, @exit_payload])
      refute_in(log, [@exit_topic, @exit_payload])
      for e <- probe_events(), do: refute_in(event_dump(e), [@exit_topic, @exit_payload])
    end
  end

  # --- criterion 8: atom count --------------------------------------------------------

  describe "criterion 8: atoms" do
    test "the atom count is the same before and after 10 000 PUBLISH messages" do
      start_stack()
      %{broker: broker, client: client} = start_connected()

      kinds = fn i ->
        case rem(i, 5) do
          0 -> "atoms/bad/+/#{i}"
          1 -> <<"atoms/bad-utf8/", 0xFF, Integer.to_string(i)::binary>>
          _ -> "atoms/unique/topic_#{i}_#{System.unique_integer([:positive])}"
        end
      end

      # Warm up: load the code of each path before the count.
      :ok = FakeMqttClient.publish_many(client, 10, fn i -> {kinds.(i), "warm"} end)
      sync(broker)
      Process.sleep(100)

      before = :erlang.system_info(:atom_count)

      for chunk <- 0..49 do
        :ok =
          FakeMqttClient.publish_many(client, 200, fn i ->
            {kinds.(chunk * 200 + i + 10), "v#{i}"}
          end)

        sync(broker)
      end

      assert Store.stats().topics >= 5_000
      assert :erlang.system_info(:atom_count) == before
    end
  end

  # --- criterion 11: TLS connect options ------------------------------------------------

  # The connect options use the emqtt 1.16.2 option names: `ssl: true` and
  # `ssl_opts: [ssl:tls_client_option()]`. The fake client records the options,
  # so no network connection is necessary.

  defp tls_opts(opts) do
    assert Keyword.fetch!(opts, :ssl) == true
    ssl_opts = Keyword.fetch!(opts, :ssl_opts)
    assert Keyword.keyword?(ssl_opts)
    ssl_opts
  end

  # A :ciphers entry can be a suite map or an OpenSSL or RFC suite name.
  defp normalize_suite(%{} = suite), do: suite
  defp normalize_suite(name) when is_list(name), do: normalize_suite(to_string(name))

  defp normalize_suite(name) when is_binary(name),
    do: :ssl.str_to_suite(String.to_charlist(name))

  defp write_ca_file(dir) do
    %{cert: der} = :public_key.pkix_test_root_cert(~c"Lens Test CA", [])
    path = Path.join(dir, "ca.pem")
    File.write!(path, :public_key.pem_encode([{:Certificate, der, :not_encrypted}]))
    {path, der}
  end

  defp assert_cacerts_from_file(ssl_opts, path, der) do
    case Keyword.fetch(ssl_opts, :cacerts) do
      {:ok, cacerts} ->
        assert cacerts == [der]
        refute Keyword.has_key?(ssl_opts, :cacertfile)

      :error ->
        assert ssl_opts |> Keyword.fetch!(:cacertfile) |> to_string() == path
    end
  end

  describe "criterion 11: TLS connect options" do
    for version <- ["5.0", "3.1.1"] do
      test "tls = true gives TLS 1.2/1.3, verify_peer, SNI and hostname check (#{version})" do
        start_stack()

        %{opts: opts} =
          start_connected(
            broker: broker_config(tls: true, port: 8883, protocol_version: unquote(version))
          )

        ssl_opts = tls_opts(opts)

        assert ssl_opts |> Keyword.fetch!(:versions) |> Enum.sort() == [:"tlsv1.2", :"tlsv1.3"]
        assert Keyword.fetch!(ssl_opts, :verify) == :verify_peer
        assert Keyword.fetch!(ssl_opts, :server_name_indication) == String.to_charlist(@host)

        # No verify_fun that could accept a certificate that does not verify.
        refute Keyword.has_key?(ssl_opts, :verify_fun)

        # Hostname check against host with the HTTPS rules (wildcard names).
        check = Keyword.fetch!(ssl_opts, :customize_hostname_check)
        match_fun = Keyword.fetch!(check, :match_fun)
        assert is_function(match_fun, 2)

        assert match_fun == :public_key.pkix_verify_hostname_match_fun(:https) or
                 match_fun.({:dns_id, String.to_charlist(@host)}, {:dNSName, ~c"*.example.org"}) ==
                   true
      end
    end

    # ml-mna.5.2: with no :ciphers key, emqtt sets ssl:cipher_suites(all, V), which
    # has RC4, DES and 3DES suites for TLS 1.2. The Broker must set :ciphers itself.
    for version <- ["5.0", "3.1.1"] do
      test "tls = true gives only OTP default cipher suites, no RC4, DES or 3DES (#{version})" do
        start_stack()

        %{opts: opts} =
          start_connected(
            broker: broker_config(tls: true, port: 8883, protocol_version: unquote(version))
          )

        ssl_opts = tls_opts(opts)

        assert Keyword.has_key?(ssl_opts, :ciphers),
               "ssl_opts has no :ciphers key; emqtt then offers ssl:cipher_suites(all, V)"

        ciphers = ssl_opts |> Keyword.fetch!(:ciphers) |> Enum.map(&normalize_suite/1)
        assert ciphers != []

        default =
          :ssl.cipher_suites(:default, :"tlsv1.3") ++ :ssl.cipher_suites(:default, :"tlsv1.2")

        for suite <- ciphers do
          assert suite in default, "suite not in the OTP default list: #{inspect(suite)}"
          refute suite.cipher in [:rc4_128, :des_cbc, :"3des_ede_cbc"]
        end
      end
    end

    test "tls = true and no ca_file gives the system CA store" do
      start_stack()
      %{opts: opts} = start_connected(broker: broker_config(tls: true, port: 8883))

      ssl_opts = tls_opts(opts)

      assert Keyword.fetch!(ssl_opts, :cacerts) == :public_key.cacerts_get()
      refute Keyword.has_key?(ssl_opts, :cacertfile)
    end

    @tag :tmp_dir
    test "tls = true and ca_file gives the CA certificates of the file", %{tmp_dir: dir} do
      {path, der} = write_ca_file(dir)
      start_stack()

      %{opts: opts} =
        start_connected(broker: broker_config(tls: true, port: 8883, ca_file: path))

      ssl_opts = tls_opts(opts)

      assert Keyword.fetch!(ssl_opts, :verify) == :verify_peer
      assert_cacerts_from_file(ssl_opts, path, der)
    end

    for version <- ["5.0", "3.1.1"] do
      test "tls = false gives no ssl options (#{version})" do
        start_stack()

        %{opts: opts} =
          start_connected(broker: broker_config(tls: false, protocol_version: unquote(version)))

        assert Keyword.get(opts, :ssl, false) == false
        refute Keyword.has_key?(opts, :ssl_opts)
      end
    end
  end
end

defmodule MqttLens.BrokerTest.RecordingStore do
  @moduledoc false
  # A Store stub: it tells the test process about each put/1, then calls the real Store.
  def put(%{topic: topic} = msg) do
    case Process.whereis(MqttLens.BrokerTest.Probe) do
      nil -> :ok
      pid -> send(pid, {:store_put, topic})
    end

    MqttLens.Store.put(msg)
  end
end

defmodule MqttLens.BrokerTest.GatedStore do
  @moduledoc false
  # A Store stub for the flood tests. The first put/1 runs in the Broker
  # process: it tells the test process, then blocks with no timeout until the
  # Broker process gets {GatedStore, :open}. Then it and all later put/1 calls
  # call the real Store.
  def put(msg) do
    unless Process.get({__MODULE__, :opened}) do
      send(MqttLens.BrokerTest.Probe, {:gated_put, self()})

      receive do
        {__MODULE__, :open} -> Process.put({__MODULE__, :opened}, true)
      end
    end

    MqttLens.Store.put(msg)
  end
end

defmodule MqttLens.BrokerTest.RaisingStore do
  @moduledoc false
  # A Store stub that raises inside the Broker, with the topic and the payload in the message.
  def put(%{topic: topic, payload: payload}) do
    raise RuntimeError, "store stub failed for " <> topic <> " with " <> payload
  end
end

defmodule MqttLens.BrokerTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
