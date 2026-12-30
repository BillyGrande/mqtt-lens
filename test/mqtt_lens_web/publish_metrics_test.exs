defmodule MqttLensWeb.PublishMetricsTest do
  @moduledoc """
  The two metrics of sending in `GET /metrics` (ml-orl.9, criteria 1 and 2).

  Spec: architecture/observability.md, "Audit of sending" (the line "Metrics") and "Prometheus
  metrics" (the rules). The telemetry event is in `MqttLens.PublishTelemetryTest`, the other
  metrics and the text format in `MqttLensWeb.MetricsTest`.

  ## Contract

  | Metric | Type | Series |
  |---|---|---|
  | `mqtt_lens_publish_requests_total` | counter | `result` = `sent`, `refused`, `unknown` |
  | `mqtt_lens_publish_connected` | gauge, 1 or 0 | one, with no label |

    * With `enabled: true` in the app env `:publish`, read at the scrape, the two metrics are in
      the text, with all three series of the counter from the start. Else none of them is there,
      and the text has the same metrics as before this task.
    * The counter adds the `count` of the event. An event with a different result (or none) is
      not counted and makes no series. There is no series `other`.
    * The gauge is `MqttLens.Publisher.status/0` at the scrape. It sends no message to the send
      process. With no process it is 0.
    * `MqttLensWeb.Telemetry.metrics/0` has the sum `mqtt_lens.publish.request.count` with the
      tag `result`.

  Not async: the tests restart `MqttLensWeb.Telemetry` and use the registered names of sending.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup, only: [topic: 0, wait_until: 1]
  import MqttLens.PublishSetup
  import Phoenix.ConnTest

  alias MqttLens.FakePublishClient, as: Fake
  alias MqttLens.Publish
  alias MqttLens.TestAuditDevice, as: Device

  @endpoint MqttLensWeb.OpsEndpoint

  @moduletag :capture_log

  @event [:mqtt_lens, :publish, :request]
  @requests "mqtt_lens_publish_requests_total"
  @connected "mqtt_lens_publish_connected"

  # The counters start from 0 in each test.
  setup do
    restart_telemetry(fn -> :ok end)
    :ok
  end

  # Runs `fun` while the telemetry supervisor of the application is stopped.
  defp restart_telemetry(fun) do
    :ok = Supervisor.terminate_child(MqttLens.Supervisor, MqttLensWeb.Telemetry)

    try do
      fun.()
    after
      {:ok, _pid} = Supervisor.restart_child(MqttLens.Supervisor, MqttLensWeb.Telemetry)
    end
  end

  defp scrape do
    conn = get(build_conn(), "/metrics")
    assert conn.status == 200
    conn.resp_body
  end

  # The names of all metrics in the text.
  defp names(body),
    do: for([_, name] <- Regex.scan(~r/^# TYPE (\S+) /m, body), do: name)

  # The series of a metric. Its lines are together, after one HELP line and one TYPE line.
  defp series(body, name, type) do
    lines = for line <- String.split(body, "\n"), line =~ ~r/\A(# \w+ )?#{name}\b/, do: line
    assert lines != [], "#{name} is not in the text"
    assert [help, type_line | series] = lines
    assert help =~ ~r/\A# HELP #{name} \S/
    assert type_line == "# TYPE #{name} #{type}"
    assert body =~ Enum.join(lines, "\n") <> "\n"
    series
  end

  defp requests(sent, refused, unknown) do
    [
      ~s(#{@requests}{result="refused"} #{refused}),
      ~s(#{@requests}{result="sent"} #{sent}),
      ~s(#{@requests}{result="unknown"} #{unknown})
    ]
  end

  defp scraped_requests, do: scrape() |> series(@requests, "counter") |> Enum.sort()
  defp scraped_connected, do: series(scrape(), @connected, "gauge")

  defp await_connected(value) do
    assert wait_until(fn -> scraped_connected() == ["#{@connected} #{value}"] end),
           "the text has #{inspect(scraped_connected())}, not #{value}"
  end

  defp execute(measurements, metadata), do: :telemetry.execute(@event, measurements, metadata)

  # --- the counter ------------------------------------------------------------------------

  describe "publish_requests_total" do
    test "has its three series with 0 from the start" do
      start_world()
      assert scraped_requests() == requests(0, 0, 0)
    end

    test "counts each result one time, and not a prepare that passes" do
      world = start_world()
      page = page()

      assert {:ok, draft} = Publish.prepare(page, topic(), "on")
      assert scraped_requests() == requests(0, 0, 0)

      assert confirm(page, draft) == :sent
      assert scraped_requests() == requests(1, 0, 0)

      assert Publish.prepare(page, "lab/other", "on") == {:refused, :not_permitted}
      assert scraped_requests() == requests(1, 1, 0)

      assert confirm(page, draft(topic: "lab/other")) == {:refused, :not_permitted}
      assert scraped_requests() == requests(1, 2, 0)

      Device.set_mode(world.device, {:error, :eio})
      assert confirm(page, draft()) == {:refused, :audit_failed}
      assert scraped_requests() == requests(1, 3, 0)

      Device.set_mode(world.device, :ok)
      assert confirm(page, draft()) == :sent
      assert scraped_requests() == requests(2, 3, 0)

      Fake.set_answer({:error, :closed})
      assert confirm(page, draft()) == :unknown
      assert scraped_requests() == requests(2, 3, 1)
    end

    test "does not count a result that is not one of the three, and it makes no series" do
      start_world()

      for result <- [
            :other,
            :audit_failed,
            :outside_value,
            nil,
            "sent",
            "outside-value",
            {:refused, :not_permitted},
            [:sent],
            %{result: :sent}
          ] do
        execute(%{count: 1}, %{result: result})
      end

      execute(%{count: 1}, %{})
      assert scraped_requests() == requests(0, 0, 0)
      refute scrape() =~ ~r/outside|audit_failed|not_permitted/
    end

    test "a wrong event does not stop the count of the next events" do
      start_world()

      for measurements <- [%{}, %{count: nil}, %{count: "x"}, %{count: -1}, %{count: 1.5}],
          result <- [:sent, :refused, :unknown, nil] do
        execute(measurements, %{result: result})
      end

      assert scraped_requests() == requests(0, 0, 0)
      for result <- [:sent, :refused, :unknown], do: execute(%{count: 1}, %{result: result})
      assert scraped_requests() == requests(1, 1, 1)
    end

    test "counts when a different handler fails" do
      start_world()
      id = {__MODULE__, make_ref()}
      :ok = :telemetry.attach(id, @event, &__MODULE__.fail/4, nil)
      on_exit(fn -> :telemetry.detach(id) end)

      assert confirm(page(), draft()) == :sent
      assert scraped_requests() == requests(1, 0, 0)
    end

    test "a send works while the telemetry supervisor is stopped, and the next one counts" do
      start_world()
      page = page()
      restart_telemetry(fn -> assert confirm(page, draft()) == :sent end)
      assert scraped_requests() == requests(0, 0, 0)
      assert confirm(page, draft()) == :sent
      assert scraped_requests() == requests(1, 0, 0)
    end
  end

  @doc false
  def fail(_event, _measurements, _metadata, _config), do: raise("marker-handler")

  # --- the gauge --------------------------------------------------------------------------

  describe "publish_connected" do
    test "is 0 with sending on and no send process" do
      start_world(publisher: :off)
      assert scraped_connected() == ["#{@connected} 0"]
      assert scraped_requests() == requests(0, 0, 0)
    end

    test "is 1 when the connection is up, 0 when it is lost and 1 after a new one" do
      world = start_world()
      assert scraped_connected() == ["#{@connected} 1"]

      # The send process waits in the connect. The scrape does not wait for it.
      Fake.push_connects([:wait])
      Fake.server_disconnect(world.client, 0x8B)
      assert_receive {:fake_publish, :connect_waits, caller}, 3_000
      scrape = Task.await(Task.async(&scrape/0), 2_000)
      assert series(scrape, @connected, "gauge") == ["#{@connected} 0"]

      Fake.release_connect(caller)
      await_connected(1)
    end

    test "is 0 after a crash of the send process" do
      world = start_world()
      assert scraped_connected() == ["#{@connected} 1"]
      ref = Process.monitor(world.publisher)
      Process.exit(world.publisher, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, :killed}, 3_000
      await_connected(0)
    end

    test "stays 1 after a restart of the telemetry supervisor" do
      start_world()
      restart_telemetry(fn -> :ok end)
      assert scraped_connected() == ["#{@connected} 1"]
    end

    test "the scrape gives the send process no message and does not wait for it" do
      world = start_world()
      :ok = :sys.suspend(world.publisher)

      try do
        scrape = Task.await(Task.async(&scrape/0), 2_000)
        assert series(scrape, @connected, "gauge") == ["#{@connected} 1"]
        assert Process.info(world.publisher, :message_queue_len) == {:message_queue_len, 0}
      after
        :sys.resume(world.publisher)
      end
    end
  end

  # --- sending is off ---------------------------------------------------------------------

  describe "with sending off" do
    for {name, publish} <- [
          {"no value", nil},
          {"enabled: false", [enabled: false]},
          {"a value that is not true", [enabled: "true"]}
        ] do
      @tag publish: publish
      test "(#{name}) the text has none of the two, also with events and a connection",
           %{publish: publish} do
        config = MqttLens.PublisherSetup.publish_config(:option_a)
        start_world(publish: publish)
        for result <- [:sent, :refused, :unknown], do: execute(%{count: 1}, %{result: result})
        assert MqttLens.Publisher.status() == :connected

        off = scrape()
        refute off =~ "publish"

        # The value is read at the scrape. All other metrics are the same.
        Application.put_env(:mqtt_lens, :publish, config)
        on = names(scrape())
        assert Enum.sort(on -- names(off)) == [@connected, @requests]
        assert names(off) -- on == []
      end
    end
  end

  # --- criterion 2 ------------------------------------------------------------------------

  describe "no external value (criterion 2)" do
    test "the text has no topic, sub, role, session or payload of a send or a refusal" do
      start_world()
      page = page(sub: "marker-sub", roles: ["marker-role"])
      before = names(scrape())

      assert confirm(page, draft(payload: "marker-payload")) == :sent
      assert confirm(page, draft(topic: "lab/other")) == {:refused, :not_permitted}

      assert Publish.prepare(page, "lab/other", "marker-payload") ==
               {:refused, :not_permitted}

      body = scrape()
      assert names(body) == before
      assert body |> series(@requests, "counter") |> Enum.sort() == requests(1, 2, 0)

      for text <- ["marker", "lab/", "lab-tester", "not_permitted", page.session_ref],
          do: refute(body =~ text)
    end

    test "an event with more metadata than the result adds nothing to the text" do
      start_world()
      execute(%{count: 1}, %{result: :sent, topic: "outside-topic", sub: "outside-sub"})
      body = scrape()
      assert body |> series(@requests, "counter") |> Enum.sort() == requests(1, 0, 0)
      refute body =~ "outside"
    end
  end

  test "the list of the telemetry metrics has the counter with only the tag result" do
    metrics = for m <- MqttLensWeb.Telemetry.metrics(), :publish in m.name, do: m
    assert [%Telemetry.Metrics.Sum{} = sum] = metrics
    assert sum.name == @event ++ [:count]
    assert sum.event_name == @event
    assert sum.measurement == :count
    assert sum.tags == [:result]
  end
end
