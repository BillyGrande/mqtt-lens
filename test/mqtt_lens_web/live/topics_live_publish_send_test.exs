defmodule MqttLensWeb.TopicsLivePublishSendTest do
  @moduledoc """
  The send and its result on the page of `MqttLensWeb.TopicsLive` (ml-orl.8, criteria 1 and 4).

  Spec: features/publish.md, P4.10, P5.2, P7.3, P7.5 and section 8, and the decisions 1 to 7 of
  the ORCHESTRATOR comment of 2026-12-30. The contract of the elements is in
  `MqttLensWeb.PublishPage`.

  ## The calls

  The page calls `MqttLens.Publish` in a process of its own (`start_async`), each call with its
  own name. The first argument is a map with exactly `current_user`, `session_ref` and
  `send_access`. The page takes the draft out of its state before it starts the call.

  Choices that the spec does not name (the strict ones):

    * P8.2 is for each result of a confirm that had no draft, not only for `draft_missing`. A
      double click at the limit of the user gives `rate_limited` for the second click. That text
      must not say `Not sent.` for a message that the app sent.
    * This is also true while the send is in work: its text comes later.

  Not async: the tests use registered processes and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLens.PublisherSetup,
    only: [publish_calls: 0, publish_calls: 1, topic: 0, wait_until: 1, wait_until: 2]

  import MqttLensWeb.PublishPage
  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLens.FakePublishClient
  alias MqttLens.Publish.Draft
  alias MqttLens.Publish.Limits
  alias MqttLens.Publisher
  alias MqttLens.PublishSetup
  alias MqttLens.TestAuditDevice
  alias MqttLensWeb.StoreFixtures

  @moduletag :capture_log

  # The fake client can answer after some time.
  @slow [client_timeout: 3_000]

  @other_id String.duplicate("0", 32)
  @not_sent ~r/^Not sent\. \S/

  defp start(opts \\ []) do
    world = start_page_world(opts)
    {view, token} = open()
    %{world: world, view: view, token: token}
  end

  # The next reads of the session give these values.
  defp change_access(view, changes) do
    replace_access(view, fn real ->
      {:ok, access} = real.()
      {:ok, Map.merge(access, changes)}
    end)
  end

  defp busy?(view), do: shows?(view, "#publish-busy")

  defp await_idle(view),
    do: assert(wait_until(fn -> not busy?(view) end, 7_000), "the send is still in work")

  # The reasons of the lines of a confirm.
  defp reasons(world, count) do
    for %{"event" => "publish_result"} = line <- PublishSetup.await_lines(world, count),
        do: line["reason"] || line["result"]
  end

  describe "a send" do
    test "goes to the broker one time, and the text has the time in UTC (P8)" do
      %{view: view, world: world, token: token} = start()
      id = draft!(view, topic(), " on\n")
      from = DateTime.utc_now()
      confirm(view, id)
      text = await_result(view, sent_text())

      [_, shown] = Regex.run(sent_text(), text)
      seconds = max(DateTime.diff(DateTime.utc_now(), from), 0) + 1

      times =
        for n <- 0..seconds, do: from |> DateTime.add(n) |> Calendar.strftime("%H:%M:%S")

      assert shown in times
      assert [%{topic: "lab/test/a/set", payload: " on\n"}] = publish_calls()
      refute shows?(view, "#publish-draft")
      refute busy?(view)

      {:ok, %{session_ref: ref}} = Sessions.send_access(token)
      assert [start, sent] = PublishSetup.lines(world)
      assert %{"event" => "publish_start", "stage" => "confirm"} = start
      assert %{"event" => "publish_result", "result" => "sent", "size" => 4} = sent
      assert start["session_ref"] == ref and sent["session_ref"] == ref
      assert start["sub"] == "user-1" and start["roles"] == ["lab-tester"]
    end

    test "SECURITY: the call gets only the three values of the page, not its state" do
      %{view: view} = start()
      session = trace()
      id = draft!(view, topic(), "on")
      confirm(view, id)
      await_result(view, sent_text())

      assert [{one, :prepare, [page, "lab/test/a/set", "on"]}, {two, :confirm, args}] =
               calls(session)

      assert [^page, ^id, %Draft{id: ^id}] = args
      assert Enum.sort(Map.keys(page)) == [:current_user, :send_access, :session_ref]
      assert view.pid not in [one, two]
    end

    test "P8.3: a message that comes back shows as each other message" do
      %{view: view} = start()
      confirm(view, draft!(view, topic(), "same"))
      await_result(view, sent_text())

      items =
        for _ <- 1..2 do
          %{seq: seq} = StoreFixtures.put_message!(topic(), "same")
          message = {:mqtt_lens, :batch, [{topic(), seq}]}
          :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
          assert wait_until(fn -> shows?(view, "#messages-#{seq}") end)
          html = view |> query("#messages-#{seq}") |> LazyHTML.to_html()
          Regex.replace(~r/messages-\d+|\d\d:\d\d:\d\d|datetime="[^"]*"/, html, "")
        end

      assert [same, same] = items
    end
  end

  describe "criterion 4, P4.10: one confirmation gives one send" do
    test "a double click" do
      %{view: view, world: world} = start()
      id = draft!(view)
      confirm(view, id)
      confirm(view, id)
      await_result(view, sent_text())

      assert [_one] = publish_calls()
      assert Enum.sort(reasons(world, 3)) == ["draft_missing", "sent"]
      # P8.2.
      assert result(view) =~ sent_text()
    end

    # The page is not read after the events: see send_frames/4.
    test "many confirm events that wait at the same time" do
      %{view: view, world: world} = start(publisher: @slow)
      FakePublishClient.set_answer({:delay, 200})
      id = draft!(view)
      frames = send_frames(view, "confirm_publish", %{"draft" => id}, 5)

      :ok = :sys.suspend(view.pid)
      frames.()
      :ok = :sys.resume(view.pid)

      expected = List.duplicate("draft_missing", 4) ++ ["sent"]
      assert Enum.sort(reasons(world, 6)) == expected
      assert [_one] = publish_calls()
    end

    test "confirm events of two pages of one session, with the draft of one page" do
      %{view: view, token: token} = start()
      other = open_page(token)
      id = draft!(view)
      confirm(other, id)
      confirm(view, id)
      confirm(other, id)

      await_result(view, sent_text())
      await_result(other, @not_sent)
      assert [_one] = publish_calls()
    end

    test "the draft is gone before the call has a result" do
      %{view: view} = start()
      id = draft!(view)
      hold_calls(view)
      confirm(view, id)
      call = await_held()

      refute shows?(view, "#publish-draft")
      confirm(view, id)
      release(call)
      await_result(view, sent_text())
      assert [_one] = publish_calls()
      refute_received {:reads, _pid}
    end
  end

  describe "P8.2: the text of a send stays" do
    test "while the send is in work, a second click says nothing" do
      %{view: view} = start(publisher: @slow)
      FakePublishClient.set_answer({:delay, 1_000})
      id = draft!(view)
      confirm(view, id)
      confirm(view, id)
      Process.sleep(200)

      assert busy?(view)
      refute result(view) =~ "Not sent"
      await_result(view, sent_text())
      refute busy?(view)
    end

    test "a second click at the limit of the user does not say that the message is not sent" do
      %{view: view, world: world} = start()
      # Two tokens stay: one for the prepare and one for the confirm.
      for _ <- 1..(PublishSetup.burst() - 2), do: :ok = Limits.take_user("user-1")
      id = draft!(view)
      confirm(view, id)
      sent = await_result(view, sent_text())

      confirm(view, id)
      assert "rate_limited" in reasons(world, 3)
      assert result(view) == sent
    end

    test "the text of unknown stays too" do
      %{view: view} = start()
      FakePublishClient.set_answer({:exit, :boom})
      id = draft!(view)
      confirm(view, id)
      await_result(view, unknown_text())
      confirm(view, id)
      Process.sleep(200)
      assert result(view) == unknown_text()
    end

    test "with no send before it, a confirm with no draft says Not sent." do
      %{view: view} = start()
      confirm(view, @other_id)
      await_result(view, @not_sent)
      refute busy?(view)
    end

    test "a refusal of a later message replaces it" do
      %{view: view} = start()
      confirm(view, draft!(view))
      await_result(view, sent_text())
      prepare(view, "lab/other")
      await_result(view, "Not sent. You cannot send to this topic.")
    end
  end

  describe "while a call is in work (the call can take 6 s)" do
    test "the page shows it, has no active button Send, and stays usable" do
      %{view: view} = start(publisher: @slow)
      FakePublishClient.set_answer({:delay, 1_500})
      StoreFixtures.put_message!("lab/a", "READ-1")
      confirm(view, draft!(view, topic(), "first"))

      assert squish(text(view, "#publish-busy")) != ""
      # A draft of the next message can come while the first one is in work.
      draft!(view, topic(), "second")
      send = ~s{#publish-draft button[phx-click="confirm_publish"]}
      refute shows?(view, "#{send}:not([disabled])")

      render_click(view, "select_topic", %{"topic" => "lab/a"})
      assert text(view, "#detail-payload") =~ "READ-1"
      assert busy?(view)

      # The result of the first message comes, and the new draft stays.
      await_result(view, sent_text())
      refute busy?(view)
      assert shows?(view, "#{send}:not([disabled])")
      assert text(view, "#publish-draft-payload") == "second"
      assert [%{payload: "first"}] = publish_calls()
    end

    test "200 messages of the broker do not stop the page, and the result shows" do
      %{view: view} = start(publisher: @slow)
      ref = Process.monitor(view.pid)
      FakePublishClient.set_answer({:delay, 1_000})
      confirm(view, draft!(view))
      %{seq: seq} = StoreFixtures.put_message!("lab/a", "1")

      for n <- 1..200 do
        message = {:mqtt_lens, :batch, [{"lab/a", seq}]}
        :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
        if rem(n, 20) == 0, do: render_click(view, "expand_node", %{"node" => "lab"})
      end

      await_result(view, sent_text())
      refute_received {:DOWN, ^ref, :process, _pid, _reason}
    end

    test "the result of a send shows also when a cancel or a prepare comes after it" do
      %{view: view, world: world} = start(publisher: @slow)
      FakePublishClient.set_answer({:delay, 800})

      for event <- [&cancel/1, &prepare/1, &prepare(&1, "lab/other")] do
        confirm(view, draft!(view))
        event.(view)
        assert busy?(view)
        await_idle(view)
        await_result(view, sent_text())
        assert [_one] = publish_calls(20)
        # A different text, so that the next one is new.
        prepare(view, "lab/none")
        await_result(view, "Not sent. You cannot send to this topic.")
        PublishSetup.advance(world, 60_000)
      end
    end
  end

  describe "a call that ends with an exit (decision 5)" do
    setup do
      context = start()
      Map.put(context, :session, trace())
    end

    test "of confirm_publish gives the text of unknown", %{view: view, session: session} do
      id = draft!(view)
      hold_calls(view)
      confirm(view, id)
      await_held()
      assert {pid, :confirm, _args} = List.last(calls(session))
      kill_call(view, pid)

      await_result(view, unknown_text())
      refute busy?(view)
      assert shows?(view, "#publish-form")
    end

    test "of prepare_publish gives a refusal and no draft", %{view: view, session: session} do
      hold_calls(view)
      prepare(view)
      await_held()
      assert [{pid, :prepare, _args}] = calls(session)
      kill_call(view, pid)

      await_result(view, @not_sent)
      refute shows?(view, "#publish-draft")
      assert publish_calls() == []
    end

    test "of a prepare_publish that is void says nothing", %{view: view, session: session} do
      hold_calls(view)
      prepare(view)
      await_held()
      assert [{pid, :prepare, _args}] = calls(session)
      cancel(view)
      kill_call(view, pid)

      Process.sleep(100)
      assert result(view) == ""
    end
  end

  describe "section 8: the texts" do
    test "each error after the call of the MQTT client is unknown" do
      %{view: view, world: world} = start()

      for answer <- [{:error, :closed}, {:exit, :boom}, :hang] do
        assert wait_until(fn -> Publisher.status() == :connected end)
        FakePublishClient.set_answer(answer)
        confirm(view, draft!(view))
        await_idle(view)
        assert result(view) == unknown_text(), inspect(answer)
        assert [_one] = publish_calls(20)
        PublishSetup.advance(world, 60_000)
        cancel(view)
      end
    end

    test "not_connected, also when the connection stops after the draft" do
      %{view: view, world: world} =
        start(publisher: [backoff: fn _attempt -> 60_000 end])

      id = draft!(view)
      FakePublishClient.exit_client(world.client, :closed)
      assert wait_until(fn -> Publisher.status() == :not_connected end)
      confirm(view, id)
      await_result(view, "Not sent. The app has no connection to the broker for sending.")
      assert publish_calls() == []
      assert reasons(world, 1) == ["not_connected"]
    end

    test "topic_not_allowed and not_permitted have the same text, at both events" do
      %{view: view, world: world} = start()
      text = "Not sent. You cannot send to this topic."
      other = "lab/test/a/get"

      prepare(view, other)
      await_result(view, text)
      cancel(view)

      # The deployment permits less than the role.
      id = draft!(view)
      change_publish(allowed_topics: ["lab/test/b/set"])
      confirm(view, id)
      await_idle(view)
      assert result(view) == text
      prepare(view)
      # The text does not change, so wait for the audit line.
      assert length(PublishSetup.await_lines(world, 3)) == 3
      assert result(view) == text

      # The role permits less than at the time of the draft.
      change_publish(allowed_topics: ["lab/test/+/set"])
      id = draft!(view)
      scope = PublishSetup.scope(["lab/test/b/set"])
      change_access(view, %{publish_scope: scope})
      confirm(view, id)
      await_idle(view)
      assert result(view) == text

      assert publish_calls() == []

      assert reasons(world, 4) ==
               ["not_permitted", "topic_not_allowed", "topic_not_allowed", "not_permitted"]
    end

    test "window_closed, at both events (P7.3)" do
      %{view: view, world: world} = start()
      id = draft!(view)
      change_access(view, %{send_window: :closed})

      confirm(view, id)
      await_result(view, "Not sent. Log in again to send.")
      prepare(view)
      await_idle(view)
      Process.sleep(100)
      assert result(view) == "Not sent. Log in again to send."
      refute shows?(view, "#publish-draft")
      assert publish_calls() == []
      assert reasons(world, 2) == ["window_closed", "window_closed"]
    end

    test "session_ended, at both events (P7.5)" do
      %{view: view, world: world} = start()
      id = draft!(view)
      wipe_sessions_silently()

      confirm(view, id)
      await_result(view, @not_sent)
      prepare(view)
      assert reasons(world, 2) == ["session_ended", "session_ended"]
      refute shows?(view, "#publish-draft")
      assert publish_calls() == []
    end

    test "the end of the session closes the page (P7.5)" do
      %{view: view, token: token} = start()
      id = draft!(view)
      frames = send_frames(view, "confirm_publish", %{"draft" => id}, 1)
      :ok = Sessions.delete(token)
      assert_redirect(view, "/login", 1_000)
      frames.()
      assert publish_calls() == []
    end

    test "each other reason of prepare_publish has a fixed text" do
      %{view: view, world: world} = start()
      long = String.duplicate("a", 4_097)

      for {topic, payload, reason} <- [
            {"lab/test/+/set", "on", "topic_invalid"},
            {"lab/test/#", "on", "topic_invalid"},
            {"$SYS/a", "on", "topic_invalid"},
            {"", "on", "topic_invalid"},
            {"lab/test/\u202Ea/set", "on", "topic_invalid"},
            {topic(), long, "payload_too_large"}
          ] do
        # A sent message between them, so that each text is new.
        confirm(view, draft!(view))
        await_result(view, sent_text())
        prepare(view, topic, payload)
        text = await_result(view, @not_sent)

        refute text =~ reason
        refute text =~ "\u202E"
        if topic != "", do: refute(text =~ topic)
        refute shows?(view, "#publish-draft")
        assert List.last(PublishSetup.lines(world))["reason"] == reason
        PublishSetup.advance(world, 60_000)
      end

      assert length(publish_calls()) == 6
    end

    test "rate_limited: the user has too many events (P5.2)" do
      %{view: view} = start()
      PublishSetup.empty_user("user-1")
      prepare(view)
      text = await_result(view, @not_sent)
      refute text =~ "rate_limited"
      refute shows?(view, "#publish-draft")
    end

    test "each other reason of confirm_publish has a fixed text, and sends nothing" do
      %{view: view, world: world} = start()

      id = draft!(view)
      PublishSetup.empty_total()
      confirm(view, id)
      total = await_result(view, @not_sent)
      assert reasons(world, 1) == ["rate_limited_total"]
      PublishSetup.advance(world, 60_000)

      # P6.6: no audit line, no send.
      id = draft!(view)
      TestAuditDevice.set_mode(world.device, {:error, :enospc})
      confirm(view, id)
      await_idle(view)
      audit = await_result(view, @not_sent)

      for text <- [total, audit],
          do: refute(text =~ ~r/rate_limited|audit_failed|enospc/)

      assert publish_calls() == []
    end

    test "expired: the send process is busy for more than 2 s (P3.9)" do
      %{view: view, world: world} = start()
      id = draft!(view)
      :ok = :sys.suspend(world.publisher)
      confirm(view, id)
      Process.sleep(2_200)
      assert busy?(view)
      :ok = :sys.resume(world.publisher)

      await_result(view, @not_sent)
      assert publish_calls() == []
      assert reasons(world, 2) == ["expired"]
    end

    test "check_failed: a part of the checks does not run (P4.13, P5.4)" do
      %{view: view} = start(limits: :off)
      prepare(view)
      text = await_result(view, @not_sent)
      refute text =~ "check_failed"
      confirm(view, @other_id)
      assert publish_calls() == []
    end

    test "the page never says that the message is delivered (P8)" do
      %{view: view} = start()

      for answer <- [:ok, {:exit, :boom}] do
        FakePublishClient.set_answer(answer)
        confirm(view, draft!(view))
        await_idle(view)
        refute text(view, "#publish") =~ ~r/delivered|received|\bdone\b|success/i
      end
    end
  end

  describe "P5.2: the events that count" do
    test "each prepare and each confirm counts, also with no draft; cancel does not" do
      %{view: view, world: world} = start()
      for _ <- 1..20, do: cancel(view)
      for _ <- 1..5, do: confirm(view, @other_id)
      for _ <- 1..4, do: prepare(view, "lab/other")
      assert length(PublishSetup.await_lines(world, 9)) == 9

      draft!(view)
      prepare(view)
      # The audit writer writes this line at the end of its time window.
      assert "rate_limited" in reasons(world, 10)
      refute shows?(view, "#publish-draft")
    end

    test "P6.9: an event with one more key makes no call and no audit line" do
      %{view: view, world: world} = start()
      session = trace()
      id = draft!(view)

      for key <- ["qos", "retain"] do
        params = %{"topic" => topic(), "payload" => "on", key => "1"}
        render_hook(view, "prepare_publish", params)
        render_hook(view, "confirm_publish", %{"draft" => id, key => "1"})
      end

      assert [{_pid, :prepare, _args}] = calls(session)
      assert PublishSetup.lines(world) == []
      assert publish_calls() == []
    end
  end
end
