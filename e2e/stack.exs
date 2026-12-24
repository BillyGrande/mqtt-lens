# Helper of the browser test (e2e/tests/topics_xss.spec.ts). Run from the repository root:
#
#   MIX_ENV=test mix run --no-start e2e/stack.exs
#
# It starts the app on http://localhost:4000 with the real Keycloak and EMQX of
# deploy/docker-compose.yml, and publishes the XSS corpus on request. The app config
# comes from the loaders that config/runtime.exs uses, with the files of the Keycloak
# integration tests (fake values only).
#
# Protocol: each output line for the test starts with "E2E " and then has JSON.
# Each input line is the index of one item: the helper publishes it, waits until the
# Store has it, and answers. The end of the input stops the helper.
#
# e2e/tests/session_end.spec.ts also sends these commands:
#   wipe   deletes all sessions with no broadcast
#   end    deletes all sessions, with the "disconnect" broadcast of each
#   down   stops the public endpoint (the sessions stay)
#   up     starts it again
#
# e2e/tests/topics_scroll.spec.ts also sends these commands. All messages go through EMQX.
# The answer has the number of the resyncs that the Dispatcher sent.
#   fill <n>     publishes n messages to 20 topics below telemetry/dev/scroll, slowly enough
#                that no resync comes
#   resync       publishes bursts to the same 20 topics until a resync comes
#   detail <n>   publishes a payload of n lines to telemetry/dev/scroll/detail
#   topic <n>    publishes one message to telemetry/dev/scroll/new-<n>

defmodule E2e.Stack do
  alias MqttLens.Config
  alias MqttLensWeb.TopicTree
  alias MqttLensWeb.XssCorpus

  @support "test/support/integration"
  @wait_ms 20_000
  @scroll "telemetry/dev/scroll/"
  # A resync comes above 500 messages in 250 ms (MqttLens.Dispatcher).
  @fill_chunk 100
  @fill_pause_ms 100
  @burst 3_000

  def run do
    start_app()
    {:ok, publisher} = connect()
    wait_for_broker(publisher, deadline())
    count_resyncs()

    items = items()
    reply(%{ready: Enum.map(items, &Map.delete(&1, :source))})
    serve(publisher, List.to_tuple(items))
  end

  defp start_app do
    settings = Config.read_settings!(Path.join(@support, "mqtt-lens.toml"))
    app_config = Config.load!(settings, Path.join(@support, "secrets"))
    endpoint = Application.fetch_env!(:mqtt_lens, MqttLensWeb.Endpoint)
    oidc = Config.Oidc.load!(settings, endpoint[:url])

    env = [
      oidc: oidc,
      oidc_origin: app_config.issuer_origin,
      oidc_insecure_http_issuer: app_config.insecure_http_issuer,
      roles: app_config.roles,
      trusted_proxies: app_config.trusted_proxies,
      start_broker: true,
      # The subscribe-only example user of deploy/emqx/ (the same as config/dev.exs).
      broker: %{
        host: "127.0.0.1",
        port: 1883,
        tls: false,
        ca_file: nil,
        anonymous: false,
        username: "mqtt-lens",
        password: fn -> "mqtt-lens-example-only" end,
        protocol_version: "5.0",
        client_id: "mqtt-lens-e2e",
        subscribe_roots: ["#"]
      }
    ]

    for {key, value} <- env, do: Application.put_env(:mqtt_lens, key, value)

    Application.put_env(
      :mqtt_lens,
      MqttLensWeb.Endpoint,
      Keyword.merge(endpoint,
        server: true,
        http: [ip: {127, 0, 0, 1}, port: 4000],
        check_origin: Config.Oidc.check_origin(app_config.check_origin, oidc),
        secret_key_base: app_config.secret_key_base,
        session_signing_salt: app_config.signing_salt,
        session_encryption_salt: app_config.encryption_salt,
        live_view: [signing_salt: app_config.live_view_salt]
      )
    )

    {:ok, _} = Application.ensure_all_started(:mqtt_lens)
  end

  defp connect do
    {:ok, pid} =
      :emqtt.start_link(
        host: ~c"127.0.0.1",
        port: 1883,
        clientid: "e2e-publisher",
        proto_ver: :v5,
        username: "test-publisher",
        password: "test-publisher-example-only"
      )

    {:ok, _} = :emqtt.connect(pid)
    {:ok, pid}
  end

  # The app must be subscribed before the first corpus message. The role of the test user
  # does not see this topic.
  defp wait_for_broker(publisher, deadline) do
    publish(publisher, "e2e/ready", "ready")
    Process.sleep(100)

    cond do
      MqttLens.Store.last("e2e/ready") -> :ok
      System.monotonic_time(:millisecond) > deadline -> raise "the app got no message"
      true -> wait_for_broker(publisher, deadline)
    end
  end

  # Each hostile topic name carries the payload of the same corpus string. The other
  # payloads get their own harmless topic. The expected views come from the corpus.
  defp items do
    payloads = Map.new(XssCorpus.payloads(), &{&1.name, &1})

    topics =
      for topic <- XssCorpus.topics() do
        item(
          "telemetry/dev/" <> topic.source,
          "telemetry/dev/" <> topic.shown,
          Map.fetch!(payloads, topic.name)
        )
      end

    names = MapSet.new(XssCorpus.topics(), & &1.name)

    others =
      XssCorpus.payloads()
      |> Enum.reject(&MapSet.member?(names, &1.name))
      |> Enum.with_index(fn payload, i ->
        topic = "events/dev/payload-#{i}"
        item(topic, topic, payload)
      end)

    topics ++ others
  end

  defp item(topic, shown, payload) do
    hex = XssCorpus.hex(payload.source)

    %{
      name: payload.name,
      source: payload.source,
      topic: topic,
      topicAttribute: TopicTree.to_attribute(topic),
      shownTopic: shown,
      text:
        case payload.text do
          {:text, text} -> text
          :hex -> hex
        end,
      json:
        case payload.json do
          {:json, json} -> json
          :error -> nil
        end,
      hex: hex,
      cut: payload.cut
    }
  end

  defp serve(publisher, items) do
    case IO.read(:stdio, :line) do
      line when is_binary(line) ->
        handle(String.trim(line), publisher, items)
        serve(publisher, items)

      _eof ->
        :ok
    end
  end

  defp handle("wipe", _publisher, _items) do
    :sys.replace_state(MqttLens.Auth.Sessions, fn state ->
      :ets.delete_all_objects(state.sessions)
      :ets.delete_all_objects(state.by_sub)
      state
    end)

    reply(%{done: "wipe"})
  end

  defp handle("end", _publisher, _items) do
    %{sessions: table} = :sys.get_state(MqttLens.Auth.Sessions)

    for {hash, _session} <- :ets.tab2list(table),
        do: :ok = GenServer.call(MqttLens.Auth.Sessions, {:delete, hash})

    reply(%{done: "end"})
  end

  defp handle("down", _publisher, _items) do
    :ok = Supervisor.terminate_child(MqttLens.Supervisor, MqttLensWeb.Endpoint)
    reply(%{done: "down"})
  end

  defp handle("up", _publisher, _items) do
    {:ok, _} = Supervisor.restart_child(MqttLens.Supervisor, MqttLensWeb.Endpoint)
    reply(%{done: "up"})
  end

  defp handle("fill " <> n, publisher, _items) do
    scroll_reply("fill", fn ->
      1..String.to_integer(n)
      |> Enum.chunk_every(@fill_chunk)
      |> Enum.each(fn chunk ->
        for i <- chunk, do: publish_stored(publisher, "#{@scroll}t#{rem(i, 20)}", "fill #{i}")
        Process.sleep(@fill_pause_ms)
      end)
    end)
  end

  defp handle("resync", publisher, _items),
    do: scroll_reply("resync", fn -> burst(publisher, resyncs(), deadline()) end)

  defp handle("detail " <> n, publisher, _items) do
    lines = Enum.map_join(1..String.to_integer(n), "\n", &"line #{&1}")
    scroll_reply("detail", fn -> publish_stored(publisher, @scroll <> "detail", lines) end)
  end

  defp handle("topic " <> n, publisher, _items),
    do: scroll_reply("topic", fn -> publish_stored(publisher, "#{@scroll}new-#{n}", "x") end)

  defp handle(line, publisher, items) do
    index = String.to_integer(line)
    %{topic: topic, source: source} = elem(items, index)
    want = MqttLens.Store.count(topic) + 1
    publish(publisher, topic, source)
    wait_for_count(topic, want, deadline())
    reply(%{published: index})
  end

  # --- topics_scroll.spec.ts ---

  # Answers after the Dispatcher sent the last batch.
  defp scroll_reply(name, fun) do
    before = resyncs()
    fun.()
    wait_for_quiet(nil, deadline())
    reply(%{done: name, resyncs: resyncs() - before})
  end

  defp publish_stored(publisher, topic, payload) do
    want = MqttLens.Store.count(topic) + 1
    publish(publisher, topic, payload)
    wait_for_count(topic, want, deadline(), 1)
  end

  # QoS 0 has no answer of the broker, so the messages come fast.
  defp burst(publisher, before, deadline) do
    for i <- 1..@burst,
        do: :ok = :emqtt.publish(publisher, "#{@scroll}t#{rem(i, 20)}", "burst #{i}", qos: 0)

    Process.sleep(300)

    cond do
      resyncs() > before -> :ok
      System.monotonic_time(:millisecond) > deadline -> raise "the Dispatcher sent no resync"
      true -> burst(publisher, before, deadline)
    end
  end

  # No new message in two intervals of the Dispatcher.
  defp wait_for_quiet(last, deadline) do
    counts = for i <- 0..19, do: MqttLens.Store.count("#{@scroll}t#{i}")

    cond do
      counts == last -> :ok
      System.monotonic_time(:millisecond) > deadline -> raise "the messages do not stop"
      true -> Process.sleep(600) && wait_for_quiet(counts, deadline)
    end
  end

  defp count_resyncs do
    :persistent_term.put(__MODULE__, :counters.new(1, []))
    event = [:mqtt_lens, :dispatcher, :resync]
    :ok = :telemetry.attach(__MODULE__, event, &__MODULE__.count_resync/4, nil)
  end

  def count_resync(_event, _measurements, _metadata, _config),
    do: :counters.add(:persistent_term.get(__MODULE__), 1, 1)

  defp resyncs, do: :counters.get(:persistent_term.get(__MODULE__), 1)

  defp publish(publisher, topic, payload),
    do: {:ok, _} = :emqtt.publish(publisher, topic, payload, qos: 1)

  defp wait_for_count(topic, want, deadline, sleep_ms \\ 20) do
    cond do
      MqttLens.Store.count(topic) >= want ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "the app did not get the message of #{inspect(topic)}"

      true ->
        Process.sleep(sleep_ms)
        wait_for_count(topic, want, deadline, sleep_ms)
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @wait_ms

  defp reply(map), do: IO.puts("E2E " <> JSON.encode!(map))
end

E2e.Stack.run()
