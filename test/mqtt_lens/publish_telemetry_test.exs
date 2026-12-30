defmodule MqttLens.PublishTelemetryTest do
  @moduledoc """
  The telemetry event of `MqttLens.Publish` (ml-orl.9, criteria 1 and 2).

  Spec: architecture/observability.md, "Audit of sending" (the line "Metrics") and "Prometheus
  metrics" (the rules). The text of `GET /metrics` is in `MqttLensWeb.PublishMetricsTest`.

  ## Contract

    * The event is `[:mqtt_lens, :publish, :request]` with the measurements `%{count: 1}` and the
      metadata `%{result: :sent | :refused | :unknown}`. Nothing else is in it: no reason, stage,
      topic, `sub`, role, `session_ref` or payload.
    * Each result of `confirm/3` and each refusal of `prepare/3` gives one event, also
      `audit_failed` and each `rate_limited` refusal. A `prepare/3` that passes gives none.
    * The result is the one that the caller gets. Thus a message that is sent but has no
      `publish_result` line is `:unknown` one time.
    * The event comes after the result is known and after the audit writer has the line. Thus a
      handler that raises or is slow does not change the result, the line or the send.

  Not async: the parts of a send have registered names, and one test traces all processes.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup, only: [publish_calls: 1, topic: 0]
  import MqttLens.PublishSetup

  alias MqttLens.FakePublishClient, as: Fake
  alias MqttLens.Publish
  alias MqttLens.TestAuditDevice, as: Device

  @moduletag :capture_log

  @event [:mqtt_lens, :publish, :request]

  # Calls `fun` with the measurements and the metadata of each event.
  defp attach(fun) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @event, &__MODULE__.handle_event/4, fun)
    on_exit(fn -> :telemetry.detach(id) end)
    id
  end

  @doc false
  def handle_event(@event, measurements, metadata, fun), do: fun.(measurements, metadata)

  defp attach_test do
    test = self()
    attach(fn measurements, metadata -> send(test, {:event, measurements, metadata}) end)
  end

  # The events until now and in the next 50 ms.
  defp events do
    receive do
      {:event, measurements, metadata} -> [{measurements, metadata} | events()]
    after
      50 -> []
    end
  end

  defp event(result), do: {%{count: 1}, %{result: result}}

  # --- one event for each result ----------------------------------------------------------

  describe "one event for each result of confirm/3" do
    test "sent" do
      start_world()
      attach_test()
      assert confirm(page(), draft()) == :sent
      assert events() == [event(:sent)]
    end

    for {name, answer} <- [{"an error", {:error, :closed}}, {"no answer", :hang}] do
      @tag answer: answer
      test "unknown: #{name} of the client", %{answer: answer} do
        start_world()
        attach_test()
        Fake.set_answer(answer)
        assert confirm(page(), draft()) == :unknown
        assert events() == [event(:unknown)]
      end
    end

    test "unknown: a message that is sent, with no publish_result line" do
      world = start_world(publisher: [client_timeout: 2_000])
      attach_test()
      Fake.set_answer({:delay, 300})
      page = page()
      task = Task.async(fn -> confirm(page, draft()) end)
      assert_receive {:fake_publish, :publish, _client, _call}, 3_000
      Device.set_mode(world.device, {:error, :eio})

      assert Task.await(task) == :unknown
      assert events() == [event(:unknown)]
    end

    test "refused: by a check" do
      start_world()
      attach_test()
      page = page()

      refusals = [
        {draft(topic: "lab/other"), :not_permitted},
        {draft(topic: "lab/#"), :topic_invalid},
        {draft(payload: String.duplicate("x", 5_000)), :payload_too_large}
      ]

      for {draft, reason} <- refusals do
        assert confirm(page, draft) == {:refused, reason}
        assert events() == [event(:refused)]
      end

      assert Publish.confirm(page, "x", nil) == {:refused, :draft_missing}
      assert events() == [event(:refused)]
    end

    test "refused: a check that raises, and a page with no user" do
      start_world()
      attach_test()

      assert confirm(page_with(fn -> raise "marker" end), draft()) == {:refused, :check_failed}
      assert events() == [event(:refused)]

      for page <- [nil, %{}] do
        assert confirm(page, draft()) == {:refused, :check_failed}
        assert events() == [event(:refused)]
      end
    end

    test "refused: sending is off" do
      start_world(publish: [enabled: false])
      attach_test()
      assert confirm(page(), draft()) == {:refused, :sending_off}
      assert events() == [event(:refused)]
    end

    test "refused: by the send process" do
      config = MqttLens.PublisherSetup.publish_config(:option_a, allowed_topics: ["lab/b"])
      start_world(publisher: [publish: config])
      attach_test()
      assert confirm(page(), draft()) == {:refused, :topic_not_allowed}
      assert events() == [event(:refused)]
    end

    test "refused: audit_failed" do
      start_world(device: {:error, :eio})
      attach_test()
      assert confirm(page(), draft()) == {:refused, :audit_failed}
      assert events() == [event(:refused)]
      assert publish_calls(100) == []
    end
  end

  describe "prepare/3" do
    test "gives no event when it passes. Its confirm gives one" do
      start_world()
      attach_test()
      page = page()
      assert {:ok, draft} = Publish.prepare(page, topic(), "on")
      assert events() == []
      assert confirm(page, draft) == :sent
      assert events() == [event(:sent)]
    end

    test "gives one event for a refusal, also with no audit writer" do
      start_world(device: :off)
      attach_test()
      assert Publish.prepare(page(), "lab/other", "on") == {:refused, :not_permitted}
      assert events() == [event(:refused)]
      assert Publish.prepare(nil, topic(), "on") == {:refused, :check_failed}
      assert events() == [event(:refused)]
    end
  end

  # P6.8 is only for the audit line.
  test "each rate_limited refusal gives an event, but they share one audit line" do
    world = start_world()
    attach_test()
    page = page()
    empty_user("user-1")
    for _ <- 1..4, do: assert(confirm(page, draft()) == {:refused, :rate_limited})
    for _ <- 1..3, do: assert(Publish.prepare(page, topic(), "on") == {:refused, :rate_limited})
    assert events() == List.duplicate(event(:refused), 7)
    assert Enum.sum(for line <- await_lines(world, 1), do: line["count"]) == 7
  end

  # --- after the result -------------------------------------------------------------------

  describe "the event comes after the result and after the audit line" do
    defp attach_lines(world) do
      test = self()
      attach(fn _, %{result: result} -> send(test, {:at_event, result, lines(world)}) end)
    end

    test "of a send and of an unknown result" do
      world = start_world()
      attach_lines(world)
      page = page()

      assert confirm(page, draft()) == :sent
      assert_receive {:at_event, :sent, [%{"event" => "publish_start"}, line]}
      assert %{"event" => "publish_result", "result" => "sent"} = line
      assert_received {:fake_publish, :publish, _client, _call}

      Fake.set_answer({:error, :closed})
      assert confirm(page, draft()) == :unknown
      assert_receive {:at_event, :unknown, [_, _, _, line]}
      assert %{"event" => "publish_result", "result" => "unknown"} = line
    end

    test "of a refusal at prepare and at confirm" do
      world = start_world()
      attach_lines(world)
      page = page()

      assert Publish.prepare(page, "lab/other", "on") == {:refused, :not_permitted}
      assert_receive {:at_event, :refused, [%{"stage" => "prepare", "result" => "refused"}]}

      assert confirm(page, draft(topic: "lab/other")) == {:refused, :not_permitted}
      assert_receive {:at_event, :refused, [_, %{"stage" => "confirm", "result" => "refused"}]}
    end
  end

  describe "a handler does not change the result" do
    for {name, fun} <- [
          {"raises", quote(do: fn _, _ -> raise "marker-handler" end)},
          {"throws", quote(do: fn _, _ -> throw(:marker_handler) end)},
          {"exits", quote(do: fn _, _ -> exit(:marker_handler) end)}
        ] do
      test "when it #{name}" do
        world = start_world()
        page = page()
        test = self()
        fail = unquote(fun)

        # :telemetry detaches a handler that fails, so each call needs a new one.
        attach_failing = fn ->
          attach(fn measurements, metadata ->
            send(test, {:event, measurements, metadata})
            fail.(measurements, metadata)
          end)
        end

        attach_failing.()
        assert confirm(page, draft()) == :sent
        assert events() == [event(:sent)]
        assert [_one_call] = publish_calls(100)

        attach_failing.()
        assert Publish.prepare(page, "lab/other", "on") == {:refused, :not_permitted}
        assert events() == [event(:refused)]

        Fake.set_answer({:error, :closed})
        attach_failing.()
        assert confirm(page, draft()) == :unknown
        assert events() == [event(:unknown)]

        results = for %{"result" => result} <- await_lines(world, 5), do: result
        assert results == ["sent", "refused", "unknown"]
      end
    end

    # Longer than the deadline of the checks (2 s).
    test "when it is slow" do
      world = start_world()
      test = self()

      attach(fn measurements, metadata ->
        Process.sleep(2_100)
        send(test, {:event, measurements, metadata})
      end)

      assert confirm(page(), draft()) == :sent
      assert_receive {:event, %{count: 1}, %{result: :sent}}, 3_000
      assert [_one_call] = publish_calls(100)
      assert [_start, %{"result" => "sent", "reason" => nil}] = await_lines(world, 2)
    end
  end

  # --- criterion 2 ------------------------------------------------------------------------

  # The trace sees an event with each name, also one that no handler has.
  test "no other event of the app comes with it, and no event has a value of the send" do
    start_world()
    secrets = ["marker-sub", "marker-role", "marker-payload", topic(), "lab/other"]
    page = page(sub: "marker-sub", roles: ["marker-role"])

    {results, calls} =
      trace_execute(fn ->
        {:ok, draft} = Publish.prepare(page, topic(), "marker-payload")
        refused = Publish.prepare(page, "lab/other", "marker-payload")
        [refused, confirm(page, draft), Publish.confirm(page, draft.id, nil)]
      end)

    assert results == [{:refused, :not_permitted}, :sent, {:refused, :draft_missing}]

    assert for([[:mqtt_lens | _] | _] = args <- calls, do: args) ==
             for(
               result <- [:refused, :sent, :refused],
               do: [@event, %{count: 1}, %{result: result}]
             )

    text = inspect(calls, limit: :infinity, printable_limit: :infinity)
    for secret <- [page.session_ref | secrets], do: refute(text =~ secret)
  end

  # The arguments of each call of :telemetry.execute/3 of all processes, while `fun` runs.
  defp trace_execute(fun) do
    session = :trace.session_create(:publish_telemetry_test, self(), [])

    try do
      {:module, :telemetry} = Code.ensure_loaded(:telemetry)
      assert :trace.function(session, {:telemetry, :execute, 3}, true, [:local]) == 1
      :trace.process(session, :all, true, [:call])
      # The tracer (this process) is never traced, so `fun` runs in a different process.
      result = fun |> Task.async() |> Task.await(10_000)
      ref = :trace.delivered(session, :all)
      assert_receive {:trace_delivered, :all, ^ref}, 5_000
      {result, traced_calls()}
    after
      :trace.session_destroy(session)
    end
  end

  defp traced_calls do
    receive do
      {:trace, _pid, :call, {:telemetry, :execute, args}} -> [args | traced_calls()]
    after
      0 -> []
    end
  end
end
