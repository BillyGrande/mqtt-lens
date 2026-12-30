defmodule MqttLensWeb.TopicsLivePublishLimitsTest do
  @moduledoc """
  The limits of the page with the send events, and what gets into a log (ml-orl.8, criterion 1).

  Spec: features/publish.md, P5.1, P5.5, P6.4 and P6.10; architecture/resource-safety.md
  ("Process limits (T6, T8)"). The contract of the elements is in `MqttLensWeb.PublishPage`.

  The log tests use the level `info`, as a release does. With the level `debug`, LiveView logs
  the parameters of an event. The filter of Phoenix (`config/config.exs`) has the keys `payload`
  and `draft`.

  Not async: the tests use registered processes, and change the application env and the log
  level.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLens.PublisherSetup, only: [publish_calls: 0, topic: 0, wait_until: 2]
  import ExUnit.CaptureLog
  import MqttLensWeb.PublishPage
  import Phoenix.LiveViewTest

  alias MqttLens.FakePublishClient
  alias MqttLens.PublishSetup
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLivePublishLimitsTest.LogProbe

  @moduletag :capture_log

  @max_payload 16_384
  @marker "MARKER-PAYLOAD-81c2"

  describe "P5.5: the event limits of the page" do
    test "events above 20 in one second do not get to MqttLens.Publish" do
      world = start_page_world()
      # One window for the full test.
      Application.put_env(:mqtt_lens, LiveLimits, clock: fn -> 5_000_000 end)
      {view, _token} = open()
      session = trace()

      for _ <- 1..15, do: prepare(view)
      for _ <- 1..15, do: cancel(view)
      for _ <- 1..15, do: confirm(view, String.duplicate("0", 32))

      Process.sleep(200)
      assert for({_pid, name, _args} <- calls(session), do: name) == List.duplicate(:prepare, 15)
      # The user has 10 events, and the audit lines have no more than these.
      assert Enum.all?(PublishSetup.lines(world), &(&1["reason"] == "rate_limited"))
      refute shows?(view, "#publish-draft")
    end

    test "a draft stays unsent when the confirm is above the limit" do
      start_page_world()
      Application.put_env(:mqtt_lens, LiveLimits, clock: fn -> 5_000_000 end)
      {view, _token} = open()
      id = draft!(view)
      for _ <- 1..19, do: render_hook(view, "highlight_off", %{})
      confirm(view, id)

      assert draft_id(view) == id
      assert publish_calls() == []
    end

    test "more than 100 waiting events stop the page, and no message goes out" do
      Process.flag(:trap_exit, true)
      start_page_world()
      {view, _token} = open()
      id = draft!(view)
      session = trace()
      ref = Process.monitor(view.pid)
      frames = send_frames(view, "confirm_publish", %{"draft" => id}, 150)

      :ok = :sys.suspend(view.pid)
      frames.()
      :ok = :sys.resume(view.pid)

      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :rate_limited}}, 2_000
      assert calls(session) == []
      assert publish_calls() == []
    end
  end

  describe "the largest payload (P5.1)" do
    # Each line feed shows as a mark of 12 bytes, and a client sends it as three bytes.
    test "goes from the form to the broker, below the heap limit of the page" do
      start_page_world(publish: [max_payload_bytes: @max_payload])
      {view, _token} = open()
      ref = Process.monitor(view.pid)
      payload = String.duplicate("\n", @max_payload)

      view
      |> form("#publish-form", %{"topic" => topic(), "payload" => payload})
      |> render_submit()

      assert wait_until(fn -> shows?(view, "#publish-draft") end, 5_000)
      assert squish(text(view, "#publish-draft-size")) == "#{@max_payload} bytes"

      assert text(view, "#publish-draft-payload") ==
               String.duplicate("⟨U+000A⟩", @max_payload)

      {:garbage_collection, info} = Process.info(view.pid, :garbage_collection)
      assert info[:max_heap_size].kill

      # Each tick and each event makes the page again.
      for _ <- 1..20, do: render_click(view, "highlight_on", %{})

      confirm(view, draft_id(view))
      await_result(view, sent_text())
      assert [%{payload: ^payload}] = publish_calls()
      refute_received {:DOWN, ^ref, :process, _pid, _reason}
    end

    test "a payload above max_payload_bytes is refused, and one above 16 384 bytes is rejected" do
      world = start_page_world()
      {view, _token} = open()
      session = trace()
      prepare(view, topic(), String.duplicate("a", 4_096))
      assert wait_until(fn -> shows?(view, "#publish-draft") end, 3_000)
      prepare(view, topic(), String.duplicate("a", 4_097))
      await_result(view, ~r/^Not sent\. \S/)
      assert [%{"reason" => "payload_too_large"}] = PublishSetup.lines(world)
      assert length(calls(session)) == 2

      prepare(view, topic(), String.duplicate("a", @max_payload + 1))
      await_result(view, too_long_text())
      assert calls(session) == []
      refute shows?(view, "#publish-draft")
    end
  end

  describe "a prepare_publish that LiveEvents rejects with too_long" do
    setup do
      %{world: start_page_world()}
    end

    for {name, topic, payload} <- [
          {"topic", String.duplicate("a", 1_025), "on"},
          {"payload", "lab/test/a/set", String.duplicate("a", @max_payload + 1)}
        ] do
      @topic topic
      @payload payload
      test "with a long #{name}: a text, no draft, no call and no audit line", %{world: world} do
        {view, _token} = open()
        id = draft!(view)
        session = trace()
        log = info_log(fn -> prepare(view, @topic, @payload) end)

        assert result(view) == too_long_text()
        assert [[line]] = Regex.scan(~r/authz_denied.*/, log)
        assert line == ~s(authz_denied sub="user-1" event=prepare_publish reason=too_long)
        refute shows?(view, "#publish-draft")
        assert shows?(view, "#publish-form")
        assert calls(session) == []
        assert PublishSetup.lines(world) == []

        confirm(view, id)
        assert [%{"reason" => "draft_missing"}] = PublishSetup.await_lines(world, 1)
        assert publish_calls() == []
      end
    end

    test "no other rejected event shows a text" do
      {view, _token} = open()

      for {event, params} <- [
            {"prepare_publish", %{"topic" => topic(), "payload" => "on", "qos" => "1"}},
            {"prepare_publish", %{"topic" => topic()}},
            {"prepare_publish", %{"topic" => topic(), "payload" => 1}},
            {"prepare_publish", %{"topic" => topic(), "payload" => <<0xFF>>}},
            {"confirm_publish", %{"draft" => String.duplicate("a", 1_025)}},
            {"confirm_publish", %{}},
            {"cancel_publish", %{"payload" => String.duplicate("a", 20_000)}},
            {"set_filter", %{"filter" => String.duplicate("a", 1_025)}},
            {"no_such_event", %{"payload" => String.duplicate("a", 20_000)}}
          ] do
        render_hook(view, event, params)
        assert result(view) == "", "#{event} #{params |> Map.keys() |> inspect()}"
      end
    end

    test "with a closed window there is no form, and thus no text" do
      {view, _token} = open(%{send_window_ms: 0})
      assert shows?(view, "#publish-window")
      prepare(view, topic(), String.duplicate("a", @max_payload + 1))
      assert result(view) == ""
    end

    test "it replaces the text of an earlier send, but says nothing while a send is in work" do
      {view, _token} = open()
      confirm(view, draft!(view))
      await_result(view, sent_text())
      prepare(view, topic(), String.duplicate("a", @max_payload + 1))
      assert result(view) == too_long_text()

      id = draft!(view)
      hold_calls(view)
      confirm(view, id)
      call = await_held()
      prepare(view, topic(), String.duplicate("a", @max_payload + 1))
      assert shows?(view, "#publish-busy")
      release(call)
      await_result(view, sent_text())
      refute shows?(view, "#publish-busy")
      assert [_first, _second] = publish_calls()
    end

    test "with no text before it, it says nothing while a send is in work" do
      {view, _token} = open()
      id = draft!(view)
      hold_calls(view)
      confirm(view, id)
      call = await_held()
      prepare(view, topic(), String.duplicate("a", @max_payload + 1))
      refute result(view) =~ "Not sent"
      release(call)
      await_result(view, sent_text())
    end

    test "it makes an older prepare_publish void" do
      {view, _token} = open()
      hold_calls(view)
      prepare(view)
      call = await_held()
      prepare(view, topic(), String.duplicate("a", @max_payload + 1))
      release(call)

      refute shows?(view, "#publish-draft")
      assert result(view) == too_long_text()
    end
  end

  describe "the parameter filter of Phoenix" do
    test "hides the payload and the ID of the draft, also in a debug log" do
      params = %{"draft" => "MARKER-ID-1", "payload" => @marker, "view" => "text"}

      assert Phoenix.Logger.filter_values(params) ==
               %{"draft" => "[FILTERED]", "payload" => "[FILTERED]", "view" => "text"}

      start_page_world()
      {view, _token} = open()
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)

      log =
        capture_log(fn ->
          prepare(view, topic(), @marker)
          confirm(view, "MARKER-ID-1")
        end)

      assert log =~ "confirm_publish"
      refute log =~ "MARKER"
    end
  end

  describe "P6.10: no payload in a log" do
    setup do
      world = start_page_world()
      id = :topics_live_publish_probe
      level = Logger.level()
      Logger.configure(level: :info)
      :ok = :logger.add_handler(id, LogProbe, %{config: %{pid: self()}})

      on_exit(fn ->
        :logger.remove_handler(id)
        Logger.configure(level: level)
      end)

      %{world: world}
    end

    test "SECURITY: the assigns show no payload" do
      {view, _token} = open()
      draft!(view, topic(), @marker)
      assert render(view) =~ @marker

      assigns = :sys.get_state(view.pid).socket.assigns
      refute dump(assigns) =~ @marker
    end

    test "SECURITY: a crash of the page logs no payload and no ID of a draft" do
      Process.flag(:trap_exit, true)
      {view, _token} = open()
      id = draft!(view, topic(), @marker)
      ref = Process.monitor(view.pid)
      send(view.pid, {:mqtt_lens, :batch, :not_a_list})
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000

      events = log_events()
      assert events != [], "the crash has no log event"
      for value <- [@marker, id], do: refute(dump(events) =~ value)
    end

    test "SECURITY: a send and the refusals log no payload, topic or ID, and no audit line has them",
         %{world: world} do
      {view, _token} = open()
      id = draft!(view, topic(), @marker)
      confirm(view, id)
      await_result(view, sent_text())
      confirm(view, "MARKER-ID-1")
      prepare(view, "lab/MARKER-TOPIC-1", @marker)
      FakePublishClient.set_answer({:exit, :boom})
      confirm(view, draft!(view, topic(), @marker))
      await_result(view, unknown_text())
      # Rejected by the allow-list.
      render_hook(view, "confirm_publish", %{"draft" => "MARKER-ID-1", "qos" => "1"})
      render_hook(view, "prepare_publish", %{"topic" => "MARKER-TOPIC-1", "payload" => 1})

      events = log_events()
      assert dump(events) =~ "authz_denied"
      for value <- [id, "MARKER", topic()], do: refute(dump(events) =~ value, value)

      lines = world |> PublishSetup.lines() |> Enum.map_join(&JSON.encode!/1)
      for value <- [id, @marker, "MARKER-ID-1"], do: refute(lines =~ value, value)
    end
  end

  defp info_log(fun) do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :info)
    log = capture_log(fun)
    Logger.configure(level: level)
    log
  end

  # Charlists as text, because the log events of the VM have them.
  defp dump(term),
    do: inspect(term, limit: :infinity, printable_limit: :infinity, charlists: :as_charlists)

  defp log_events(acc \\ []) do
    receive do
      {:log_probe, event} -> log_events([event | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end
end

defmodule MqttLensWeb.TopicsLivePublishLimitsTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
