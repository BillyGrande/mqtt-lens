defmodule MqttLens.PublishSendTest do
  @moduledoc """
  The send of `MqttLens.Publish.confirm/3`: the audit lines, the result `unknown` and the time
  that the page waits (ml-orl.7, criteria 1 and 4).

  Spec: features/publish.md, P3.9, P3.10, P4.3, P6.1 to P6.8 and P6.10; threat-model.md, abuse
  cases 10, 11, 12, 14 and 15. The contract is in `MqttLens.PublishChecksTest`. More of it:

    * `publish_start` is accepted before the request goes to the send process, and the
      `publish_result` line has the same `send_id`.
    * The page waits at most 6 s for the complete call: the checks, the send and the two audit
      lines. The time limits in the tests are longer, for a slow test machine.
    * Until check 4 passes, the audit line has the `sub`, `session_ref` and `roles` of the page.
      After it, it has the values of the session.

  Not async: the parts of a send have registered names.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup,
    only: [await_queued: 1, publish_calls: 1, publish_config: 2, topic: 0, wait_until: 1]

  import MqttLens.PublishSetup

  alias MqttLens.Auth.Sessions
  alias MqttLens.FakePublishClient, as: Fake
  alias MqttLens.Publish
  alias MqttLens.TestAuditDevice, as: Device
  alias MqttLens.TestAuditLogEvents, as: LogEvents

  @moduletag :capture_log

  @payload "marker-payload-6b1d"

  defp failure_events(ms \\ 200) do
    receive do
      {:log_event, %{meta: %{event: :publish_audit_failed}} = event} ->
        [LogEvents.text(event) | failure_events(ms)]

      {:log_event, _other} ->
        failure_events(ms)
    after
      ms -> []
    end
  end

  defp attach_log do
    LogEvents.attach()
    on_exit(&LogEvents.detach/0)
  end

  # Starts a confirm. Returns when the fake client has the call.
  defp confirm_in_client(page, draft) do
    task = Task.async(fn -> confirm(page, draft) end)
    assert_receive {:fake_publish, :publish, _client, call}, 3_000
    {task, call}
  end

  # --- the lines of a send ----------------------------------------------------------------

  describe "a send" do
    test "has the start line before the call and the result line after it" do
      world = start_world(publisher: [client_timeout: 2_000])
      Fake.set_answer({:delay, 300})
      page = page()
      {task, _call} = confirm_in_client(page, draft(payload: @payload))

      assert [%{"event" => "publish_start"} = start] = lines(world)
      assert Task.await(task) == :sent
      assert [^start, %{"event" => "publish_result"} = result] = await_lines(world, 2)

      key = :crypto.mac(:hmac, :sha256, secret(), "mqtt-lens publish audit payload_mac v1")
      send_id = Base.decode16!(start["send_id"], case: :lower)
      mac = Base.encode16(:crypto.mac(:hmac, :sha256, key, send_id <> @payload), case: :lower)

      for line <- [start, result] do
        assert %{"stage" => "confirm", "qos" => 0, "retain" => false, "anonymous" => true} = line
        assert line["send_id"] == start["send_id"]
        assert line["sub"] == "user-1"
        assert line["session_ref"] == page.session_ref
        assert line["roles"] == ["lab-tester"]
        assert line["topic"] == topic()
        assert line["size"] == byte_size(@payload)
        assert line["payload_mac"] == mac
      end

      refute Map.has_key?(start, "result")
      assert %{"result" => "sent", "reason" => nil} = result
      assert publish_calls(100) == []
    end

    test "gives the client the exact bytes (P4.3)" do
      start_world(publish: [max_payload_bytes: 16_384])
      page = page()

      for payload <- ["", " on ", "a\r\nb\t", "{\"é\" :  1}", String.duplicate("☂", 5_461)] do
        assert confirm(page, draft(payload: payload)) == :sent
        assert [%{payload: ^payload}] = publish_calls(100)
      end
    end

    test "a second send with the option B has anonymous: false and a new send_id" do
      world = start_world(publish: [anonymous: false])
      page = page()
      draft = draft()
      assert confirm(page, draft) == :sent
      assert confirm(page, draft) == :sent
      lines = await_lines(world, 4)
      assert Enum.all?(lines, &(&1["anonymous"] == false))
      assert [first, first, second, second] = Enum.map(lines, & &1["send_id"])
      assert first != second
    end

    # Abuse case 12.
    test "a payload and a sub with a line break and JSON text make no false line" do
      world = start_world()
      text = "x\n{\"event\":\"publish_result\",\"result\":\"sent\"}\n"
      page = page(sub: text)
      assert confirm(page, draft(payload: text)) == :sent
      assert [%{payload: ^text}] = publish_calls(100)
      assert [%{"sub" => ^text}, %{"sub" => ^text}] = await_lines(world, 2)
    end
  end

  describe "the user in the line (P6.2)" do
    test "comes from the session after check 4" do
      world = start_world()
      page = page()
      old = put_in(page.current_user.roles, ["old-role"])
      assert confirm(old, draft()) == :sent
      assert confirm(old, draft(topic: "lab/other")) == {:refused, :not_permitted}

      for line <- await_lines(world, 3), do: assert(line["roles"] == ["lab-tester"])
    end

    test "comes from the page for session_ended" do
      world = start_world()
      {page, token} = sender(sub: "user-7")
      Sessions.delete(token)
      assert Publish.prepare(page, topic(), @payload) == {:refused, :session_ended}
      assert [line] = await_lines(world, 1)

      assert %{"sub" => "user-7", "roles" => ["lab-tester"], "stage" => "prepare"} = line
      assert line["session_ref"] == page.session_ref
      assert line["topic"] == topic()
      assert line["size"] == byte_size(@payload)
    end
  end

  test "P6.8: many rate_limited refusals share one line with their number" do
    world = start_world()
    page = page()
    empty_user("user-1")
    for _ <- 1..4, do: assert(confirm(page, draft()) == {:refused, :rate_limited})
    for _ <- 1..3, do: assert(Publish.prepare(page, topic(), "on") == {:refused, :rate_limited})
    assert publish_calls(100) == []
    lines = await_lines(world, 1)
    assert Enum.all?(lines, &(&1["reason"] == "rate_limited"))
    assert lines |> Enum.map(& &1["count"]) |> Enum.sum() == 7
  end

  # --- P6.6: no audit line, no send -------------------------------------------------------

  describe "P6.6: with no publish_start line the client gets no call" do
    test "standard output gives an error" do
      attach_log()
      world = start_world(device: {:error, :eio})
      assert confirm(page(), draft()) == {:refused, :audit_failed}
      assert publish_calls(100) == []

      # One write request: the app tries to write no publish_result line.
      assert [%{"event" => "publish_start", "send_id" => id}] = await_lines(world, 1)
      assert failure_events() == ["publish_audit_failed send_id=#{id} line=start"]
    end

    test "standard output does not answer, and accepts the line later" do
      attach_log()
      world = start_world(device: :stuck)
      page = page()
      {time, result} = timed(fn -> confirm(page, draft()) end)
      assert result == {:refused, :audit_failed}
      assert time < 3_000
      Device.release(world.device)
      assert publish_calls(300) == []
      assert [%{"event" => "publish_start", "send_id" => id}] = lines(world)
      assert failure_events() == ["publish_audit_failed send_id=#{id} line=start"]
    end

    test "the writer does not run" do
      attach_log()
      start_world(device: :off)
      assert confirm(page(), draft()) == {:refused, :audit_failed}
      assert publish_calls(100) == []
      assert [text] = failure_events()
      assert text =~ ~r/\Apublish_audit_failed send_id=[0-9a-f]{32} line=start\z/
    end
  end

  # --- P6.7: no publish_result line -------------------------------------------------------

  describe "P6.7: with no publish_result line" do
    test "a refusal stays a refusal" do
      attach_log()
      world = start_world(device: {:error, :eio})
      assert confirm(page(), draft(topic: "lab/other")) == {:refused, :not_permitted}
      assert Publish.prepare(page(), "lab/other", "on") == {:refused, :not_permitted}
      assert [%{"send_id" => first}, %{"send_id" => second}] = await_lines(world, 2)

      assert failure_events() ==
               for(id <- [first, second], do: "publish_audit_failed send_id=#{id} line=result")
    end

    test "a refusal of the send process stays a refusal" do
      config = publish_config(:option_a, allowed_topics: ["lab/b"])
      world = start_world(device: :stuck, publisher: [publish: config])
      page = page()
      task = Task.async(fn -> confirm(page, draft()) end)
      assert wait_until(fn -> length(lines(world)) == 1 end)
      Device.set_mode(world.device, {:error, :eio})
      Device.answer(world.device, :ok)
      assert Task.await(task) == {:refused, :topic_not_allowed}
      assert publish_calls(100) == []
    end

    test "a message that is sent has the result unknown" do
      attach_log()
      world = start_world(publisher: [client_timeout: 2_000])
      Fake.set_answer({:delay, 300})
      {task, _call} = confirm_in_client(page(), draft())
      Device.set_mode(world.device, {:error, :eio})

      assert Task.await(task) == :unknown
      assert publish_calls(200) == []

      assert [%{"send_id" => id}, %{"send_id" => id, "result" => "sent"}] =
               await_lines(world, 2)

      assert failure_events() == ["publish_audit_failed send_id=#{id} line=result"]
    end
  end

  # --- P3.10: unknown ---------------------------------------------------------------------

  describe "P3.10: after the request, a result that is not known is unknown" do
    for {name, answer} <- [
          {"an error", {:error, :closed}},
          {"an exit", {:exit, {:shutdown, :tcp_closed}}},
          {"a raise", {:raise, %ArgumentError{message: "marker"}}},
          {"no answer", :hang}
        ] do
      @tag answer: answer
      test "#{name} of the client", %{answer: answer} do
        world = start_world()
        Fake.set_answer(answer)
        assert confirm(page(), draft()) == :unknown
        Fake.set_answer(:ok)
        assert [_one_call] = publish_calls(300)
        assert [%{"event" => "publish_start"}, result] = await_lines(world, 2)
        assert %{"result" => "unknown", "reason" => nil} = result
      end
    end

    test "a stop of the send process with the request in its mailbox" do
      world = start_world()
      page = page()
      :sys.suspend(world.publisher)
      task = Task.async(fn -> confirm(page, draft()) end)
      await_queued(world.publisher)
      Process.exit(world.publisher, :kill)
      assert Task.await(task) == :unknown
      assert publish_calls(100) == []
      assert [_start, %{"result" => "unknown", "reason" => nil}] = await_lines(world, 2)
    end

    test "a stop of the send process during the call of the client" do
      world = start_world(publisher: [client_timeout: 5_000])
      Fake.set_answer(:hang)
      {task, _call} = confirm_in_client(page(), draft())
      Process.exit(world.publisher, :kill)
      assert Task.await(task) == :unknown
      assert publish_calls(100) == []
      assert [_start, %{"result" => "unknown"}] = await_lines(world, 2)
    end
  end

  # --- the time of the page (P3.9) --------------------------------------------------------

  describe "P3.9: the time of the page" do
    test "an answer of the client after the deadline and before its limit is sent" do
      start_world(publisher: [client_timeout: 3_000])
      Fake.set_answer({:delay, 2_600})
      page = page()
      {time, result} = timed(fn -> confirm(page, draft()) end)
      assert result == :sent
      assert time >= 2_600
      assert [_one_call] = publish_calls(100)
    end

    # The slowest case: a send process that hangs, and then standard output that hangs.
    test "is at most 6 s, also with an audit line that waits" do
      world = start_world()
      page = page()
      :sys.suspend(world.publisher)

      task =
        Task.async(fn ->
          {time, result} = timed(fn -> confirm(page, draft()) end)
          Process.sleep(300)
          {time, result, Process.info(self(), :messages)}
        end)

      await_queued(world.publisher)
      Device.set_mode(world.device, :stuck)
      {time, result, messages} = Task.await(task, 15_000)
      :sys.resume(world.publisher)

      assert result == :unknown
      assert time < 6_900
      assert messages == {:messages, []}
      assert publish_calls(200) == []
    end
  end

  # --- T17: no payload in a log -----------------------------------------------------------

  describe "no log has the payload or the topic (P6.4, P6.10, abuse case 14)" do
    setup do
      level = Logger.level()
      Logger.configure(level: :debug)
      attach_log()
      on_exit(fn -> Logger.configure(level: level) end)
    end

    defp assert_clean(world) do
      for write <- Device.writes(world.device), do: refute(write =~ @payload)

      for event <- all_events() do
        text = LogEvents.dump(event)
        for secret <- [@payload, topic()], do: refute(text =~ secret)
      end
    end

    defp all_events do
      receive do
        {:log_event, event} -> [event | all_events()]
      after
        200 -> []
      end
    end

    test "with a send, a refusal and an audit line that fails" do
      world = start_world()
      page = page()
      assert {:ok, draft} = Publish.prepare(page, topic(), @payload)
      assert confirm(page, draft) == :sent
      assert Publish.confirm(page, "x", draft) == {:refused, :draft_missing}
      Device.set_mode(world.device, {:error, :eio})
      assert confirm(page, draft) == {:refused, :audit_failed}
      assert_clean(world)
    end

    test "with a check that raises or exits with the values" do
      world = start_world()
      values = {@payload, topic()}

      for fun <- [
            fn -> raise inspect(values) end,
            fn -> exit(values) end,
            fn -> throw(values) end
          ] do
        assert confirm(page_with(fun), draft(payload: @payload)) == {:refused, :check_failed}
      end

      assert_clean(world)
    end

    test "with a limit process and a send process that stop" do
      world = start_world()
      Fake.set_answer(:hang)
      {task, _call} = confirm_in_client(page(), draft(payload: @payload))
      Process.exit(world.publisher, :kill)
      assert Task.await(task) == :unknown
      Process.exit(world.limits, :kill)
      assert wait_until(fn -> not Process.alive?(world.limits) end)
      assert confirm(page(), draft(payload: @payload)) == {:refused, :check_failed}
      assert_clean(world)
    end
  end
end
