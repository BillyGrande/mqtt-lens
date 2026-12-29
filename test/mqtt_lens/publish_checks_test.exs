defmodule MqttLens.PublishChecksTest do
  @moduledoc """
  The checks 1 to 11 of a send (ml-orl.7, criteria 1, 4 and 5).

  Spec: features/publish.md, section 4 (P4.1 to P4.13) and section 5 (P5.1 to P5.4);
  threat-model.md, abuse cases 1 to 3, 5, 7, 10 and 11. The other tests are
  `MqttLens.PublishSendTest` (the send, the audit lines and the result `unknown`),
  `MqttLens.PublishLimitsTest`, `MqttLens.PublishApplicationTest`, `MqttLens.PublishCodeTest`
  and `MqttLens.Publish.LimitsTest`.

  Contract under test (the spec does not name these, the tests fix them):

    * `MqttLens.Publish.prepare(page, topic, payload)` gives `{:ok, draft}` or
      `{:refused, reason}`. It does checks 1 and 3 to 7. It makes the draft.
    * `MqttLens.Publish.confirm(page, draft_id, draft)` gives `:sent`, `:unknown` or
      `{:refused, reason}`. It does checks 1 to 11. `draft` is the value that the page had
      (`nil`: none), and the page forgets it before the call (P4.10). `draft_id` is the parameter
      of the event.
    * `page` is a map with the assigns `:current_user` (with `:sub` and `:roles`), `:session_ref`
      and `:send_access` of `MqttLensWeb.Auth`. More keys are permitted, so the assigns of the
      socket are a page.
    * `reason` is an atom of the table in section 4, also `:audit_failed`.
    * The draft is a `MqttLens.Publish.Draft` with `id` (32 lower-case hexadecimal digits, 128
      random bits), `topic`, `payload` and `made_at` (monotonic ms). `inspect/1` shows no topic
      and no payload.
    * The two functions never raise or exit, and they leave no message in the mailbox of the
      caller. They read the app env `:publish` at each event.
    * All checks before the audit line have the time until the deadline: 2 s after the start of
      the function. A check with no answer until then is `:check_failed`.

  Each refusal writes one `publish_result` line. The MQTT client gets no call.

  Not async: the parts of a send have registered names.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup, only: [publish_calls: 1, topic: 0, wait_until: 1]
  import MqttLens.PublishSetup

  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Scope
  alias MqttLens.FakePublishClient, as: Fake
  alias MqttLens.Publish
  alias MqttLens.Publish.Draft
  alias MqttLens.Publish.Limits

  @moduletag :capture_log

  @day 86_400_000

  # --- the sequence -----------------------------------------------------------------------

  # The checks of confirm in the sequence of the table. Each name is also the reason.
  @confirm [
    :rate_limited,
    :draft_missing,
    :sending_off,
    :session_ended,
    :window_closed,
    :topic_invalid,
    :payload_too_large,
    :not_permitted,
    :topic_not_allowed,
    :rate_limited_total,
    :not_connected
  ]
  @prepare @confirm -- [:draft_missing, :rate_limited_total, :not_connected]

  # Makes each check of `failures` fail, and only these.
  defp arrange(failures) do
    pick = fn reason, bad, good -> if reason in failures, do: bad, else: good end

    world =
      start_world(
        publish: [
          enabled: pick.(:sending_off, false, true),
          allowed_topics: pick.(:topic_not_allowed, ["lab/x/+/set"], ["lab/test/+/set"])
        ],
        publisher: pick.(:not_connected, :off, [])
      )

    {page, token} =
      sender(
        publish_scope: scope(pick.(:not_permitted, ["lab/y/+/set"], ["lab/test/+/set"])),
        send_window_ms: pick.(:window_closed, 0, 900_000)
      )

    pick.(:session_ended, fn -> Sessions.delete(token) end, fn -> :ok end).()
    pick.(:rate_limited, fn -> empty_user("user-1") end, fn -> :ok end).()
    pick.(:rate_limited_total, &empty_total/0, fn -> :ok end).()

    draft =
      draft(
        # An invisible character. The wildcards of the role and of the deployment match it.
        topic: pick.(:topic_invalid, "lab/test/\u200B/set", topic()),
        payload: String.duplicate("x", pick.(:payload_too_large, 4_097, 4_096)),
        made_at: System.monotonic_time(:millisecond) - pick.(:draft_expired, 60_500, 0)
      )

    %{world: world, page: page, draft: draft, id: pick.(:draft_missing, draft().id, draft.id)}
  end

  defp assert_refused(world, result, reason, stage) do
    assert result == {:refused, reason}
    assert publish_calls(100) == []
    assert [line] = await_lines(world, 1)
    assert line["event"] == "publish_result"
    assert line["result"] == "refused"
    assert line["reason"] == Atom.to_string(reason)
    assert line["stage"] == stage
    assert line["sub"] == "user-1"
    assert line["send_id"] =~ ~r/\A[0-9a-f]{32}\z/
  end

  describe "confirm" do
    for {reason, index} <- Enum.with_index(@confirm) do
      @tag failures: Enum.drop(@confirm, index)
      test "#{reason} comes before each later check", %{failures: [reason | _] = failures} do
        %{world: world, page: page, draft: draft, id: id} = arrange(failures)
        assert_refused(world, Publish.confirm(page, id, draft), reason, "confirm")
      end

      @tag reason: reason
      test "#{reason} alone is a refusal", %{reason: reason} do
        %{world: world, page: page, draft: draft, id: id} = arrange([reason])
        assert_refused(world, Publish.confirm(page, id, draft), reason, "confirm")
      end
    end

    test "draft_expired comes after draft_missing and before each later check" do
      later = Enum.drop(@confirm, 2)
      %{world: world, page: page, draft: draft, id: id} = arrange([:draft_expired | later])
      assert Publish.confirm(page, draft().id, draft) == {:refused, :draft_missing}
      assert Publish.confirm(page, id, draft) == {:refused, :draft_expired}
      assert publish_calls(100) == []
      assert [_missing, %{"reason" => "draft_expired"}] = await_lines(world, 2)
    end

    test "with no failure the message goes out one time" do
      %{world: world, page: page, draft: draft, id: id} = arrange([])
      assert Publish.confirm(page, id, draft) == :sent
      assert [%{payload: payload}] = publish_calls(100)
      assert payload == draft.payload
      assert [%{"event" => "publish_start"}, %{"result" => "sent"}] = await_lines(world, 2)
    end
  end

  describe "prepare" do
    for {reason, index} <- Enum.with_index(@prepare) do
      @tag failures: Enum.drop(@prepare, index) ++ [:rate_limited_total, :not_connected]
      test "#{reason} comes before each later check", %{failures: [reason | _] = failures} do
        %{world: world, page: page, draft: draft} = arrange(failures)

        assert_refused(
          world,
          Publish.prepare(page, draft.topic, draft.payload),
          reason,
          "prepare"
        )
      end

      @tag reason: reason
      test "#{reason} alone is a refusal", %{reason: reason} do
        %{world: world, page: page, draft: draft} = arrange([reason])

        assert_refused(
          world,
          Publish.prepare(page, draft.topic, draft.payload),
          reason,
          "prepare"
        )
      end
    end

    test "does not do checks 8 to 11, writes no line and sends nothing" do
      %{world: world, page: page} = arrange([:rate_limited_total, :not_connected])
      assert {:ok, draft} = Publish.prepare(page, topic(), "on")
      assert is_struct(draft, Draft)
      assert publish_calls(100) == []
      assert lines(world) == []
    end

    test "works with no audit writer, and a refusal stays a refusal" do
      start_world(device: :off)
      page = page()
      assert {:ok, _draft} = Publish.prepare(page, topic(), "on")
      assert Publish.prepare(page, "lab/other", "on") == {:refused, :not_permitted}
    end

    test "does not use the limit of the full app" do
      start_world()
      page = page()
      for _ <- 1..5, do: assert({:ok, _draft} = Publish.prepare(page, topic(), "on"))
      for _ <- 1..burst(), do: assert(Limits.take_total() == :ok)
      assert Limits.take_total() == :limited
    end
  end

  # --- the draft (P4.9, P4.10) ------------------------------------------------------------

  describe "the draft" do
    test "has the exact topic and payload, a random ID and its time" do
      start_world()
      page = page()
      payload = " {\"a\": 1}\r\n\t\uFE0F "
      before = System.monotonic_time(:millisecond)
      assert {:ok, first} = Publish.prepare(page, topic(), payload)
      assert {:ok, second} = Publish.prepare(page, topic(), payload)

      assert first.topic == topic()
      assert first.payload == payload
      assert first.made_at in before..System.monotonic_time(:millisecond)
      assert first.id =~ ~r/\A[0-9a-f]{32}\z/
      assert first.id != second.id

      assert Publish.confirm(page, first.id, first) == :sent
      assert [%{topic: topic, payload: ^payload}] = publish_calls(100)
      assert topic == topic()
    end

    test "inspect/1 shows no topic and no payload" do
      text = inspect(draft(payload: "marker-payload"), limit: :infinity, structs: true)
      refute text =~ "marker-payload"
      refute text =~ topic()
    end

    test "is valid for 60 s" do
      start_world()
      page = page()
      old = fn ms -> draft(made_at: System.monotonic_time(:millisecond) - ms) end

      assert confirm(page, old.(57_000)) == :sent
      assert confirm(page, old.(60_100)) == {:refused, :draft_expired}
      assert confirm(page, old.(@day)) == {:refused, :draft_expired}
      assert [_one] = publish_calls(100)
    end

    # nil == nil must not be a draft, and an ID of a different type must not raise.
    test "with no draft, or with an ID that is not the ID of the draft: draft_missing" do
      world = start_world()
      page = page()
      draft = draft()

      cases = [
        {nil, nil},
        {draft.id, nil},
        {nil, draft},
        {"", draft},
        {String.upcase(draft.id) <> " ", draft},
        {binary_part(draft.id, 0, 31), draft},
        {%{"id" => draft.id}, draft},
        {[draft.id], draft},
        {draft.id, %{}}
      ]

      for {id, draft} <- cases,
          do: assert(Publish.confirm(page, id, draft) == {:refused, :draft_missing})

      assert publish_calls(100) == []

      # P6.2: a field with no value is null.
      for line <- await_lines(world, length(cases)) do
        assert %{"reason" => "draft_missing", "topic" => nil, "payload_mac" => nil} = line
        assert line["size"] == nil
      end
    end

    test "a draft with a time that is not a number is refused" do
      start_world()
      assert {:refused, reason} = confirm(page(), draft(made_at: nil))
      assert reason in [:draft_expired, :check_failed]
      assert publish_calls(100) == []
    end
  end

  # --- check 3 ----------------------------------------------------------------------------

  test "check 3: only enabled: true is on, also with no value in the app env" do
    start_world()
    page = page()

    for value <- [nil, %{}, [], "true", %{enabled: "true"}, %{enabled: nil}, %{enabled: 1}] do
      Application.put_env(:mqtt_lens, :publish, value)
      assert Publish.prepare(page, topic(), "on") == {:refused, :sending_off}, inspect(value)
    end

    Application.delete_env(:mqtt_lens, :publish)
    assert confirm(page, draft()) == {:refused, :sending_off}
    assert publish_calls(100) == []
  end

  # --- checks 4 and 5 ---------------------------------------------------------------------

  describe "checks 4 and 5" do
    test "a session that ends between the two events" do
      start_world()
      {page, token} = sender()
      assert {:ok, draft} = Publish.prepare(page, topic(), "on")
      Sessions.delete(token)
      assert confirm(page, draft) == {:refused, :session_ended}
      assert publish_calls(100) == []
    end

    test "a window that closes between the two events (P7.3)" do
      start_world()
      page = page(send_window_ms: 300)
      assert {:ok, draft} = Publish.prepare(page, topic(), "on")
      Process.sleep(350)
      assert confirm(page, draft) == {:refused, :window_closed}
      assert publish_calls(100) == []
    end

    test "each error of the session is session_ended" do
      start_world()

      for reason <- [:expired, :not_found, :invalid] do
        page = page_with(fn -> {:error, reason} end)
        assert confirm(page, draft()) == {:refused, :session_ended}
      end

      assert publish_calls(100) == []
    end

    test "the permission of the session counts, not a value of the page" do
      start_world()
      page = Map.put(page(publish_scope: scope(["lab/y/+/set"])), :publish_scope, scope())
      assert Publish.prepare(page, topic(), "on") == {:refused, :not_permitted}
      assert confirm(page, draft()) == {:refused, :not_permitted}
      assert publish_calls(100) == []
    end

    test "a window that has no positive time is not open" do
      start_world()
      {:ok, access} = page().send_access.()

      for window <- [nil, :open, {:open, 0}, {:open, -1}, {:open, nil}, {:open, :infinity}, 5] do
        page = page_with(fn -> {:ok, %{access | send_window: window}} end)
        assert {:refused, reason} = Publish.prepare(page, topic(), "on")
        assert reason in [:window_closed, :check_failed], inspect(window)
        Limits |> Process.whereis() |> Process.alive?() |> assert()
      end
    end
  end

  # --- check 6 (P4.1 to P4.3, P5.1) -------------------------------------------------------

  describe "check 6: the topic" do
    # Each one that can match a filter is permitted by the role and by the deployment.
    for {name, topic} <- [
          {"empty", ""},
          {"plus", "lab/test/+/set"},
          {"hash", "lab/test/#"},
          {"dollar", "$lab/a"},
          {"over 1 024 bytes", "lab/test/" <> String.duplicate("a", 1_012) <> "/set"},
          {"line feed", "lab/test/a\n/set"},
          {"U+0000", "lab/test/\0/set"},
          {"DEL", "lab/test/\x7F/set"},
          {"bidi", "lab/test/\u202E/set"},
          {"variation selector", "lab/test/a\uFE0F/set"},
          {"not UTF-8", <<"lab/test/", 0xFF, "/set">>},
          {"nil", nil},
          {"list", ["lab/test/a/set"]},
          {"map", %{"a" => "b"}}
        ] do
      @tag topic: topic
      test "#{name} is topic_invalid", %{topic: topic} do
        world = start_world()
        page = page()
        assert Publish.prepare(page, topic, "on") == {:refused, :topic_invalid}
        assert confirm(page, draft(topic: topic)) == {:refused, :topic_invalid}
        assert publish_calls(100) == []
        assert [%{"topic" => nil}, %{"topic" => nil}] = await_lines(world, 2)
      end
    end

    test "1 024 bytes are permitted, and nothing is trimmed" do
      start_world()
      page = page()

      for topic <- ["lab/test/" <> String.duplicate("a", 1_011) <> "/set", "lab/test/ é /set"] do
        assert {:ok, draft} = Publish.prepare(page, topic, "on")
        assert confirm(page, draft) == :sent
        assert [%{topic: ^topic}] = publish_calls(100)
      end

      # The filter does not match a topic with a space more. The app does not remove it.
      assert Publish.prepare(page, " " <> topic(), "on") == {:refused, :not_permitted}
      assert Publish.prepare(page, topic() <> " ", "on") == {:refused, :not_permitted}
    end
  end

  describe "check 6: the payload" do
    test "0 to max_payload_bytes bytes, not characters" do
      start_world(publish: [max_payload_bytes: 6])
      page = page()

      for payload <- ["", "123456", "éüö"] do
        assert {:ok, draft} = Publish.prepare(page, topic(), payload)
        assert draft.payload == payload
      end

      for payload <- ["1234567", "éüöx"] do
        assert Publish.prepare(page, topic(), payload) == {:refused, :payload_too_large}
        assert confirm(page, draft(payload: payload)) == {:refused, :payload_too_large}
      end

      assert publish_calls(100) == []
    end

    # The spec has no reason for this. MqttLensWeb.LiveEvents rejects such an event before.
    test "a value that is not UTF-8 text is check_failed, with one line" do
      world = start_world()
      page = page()
      bad = [<<0xFF, 0xFE>>, nil, 5, ["on"], %{"a" => "b"}]

      for payload <- bad,
          do: assert(Publish.prepare(page, topic(), payload) == {:refused, :check_failed})

      assert confirm(page, draft(payload: <<0xFF>>)) == {:refused, :check_failed}
      assert confirm(page, draft(payload: nil)) == {:refused, :check_failed}
      assert publish_calls(100) == []
      lines = await_lines(world, 7)
      assert length(lines) == 7
      assert Enum.all?(lines, &(&1["reason"] == "check_failed"))
    end
  end

  # --- check 7 ----------------------------------------------------------------------------

  describe "check 7" do
    test "a deny filter of a role wins" do
      start_world()
      page = page(publish_scope: scope(["lab/test/+/set"], ["lab/test/b/#"]))
      assert confirm(page, draft(topic: "lab/test/b/set")) == {:refused, :not_permitted}
      assert confirm(page, draft(topic: "lab/test/c/set")) == :sent
      assert [%{topic: "lab/test/c/set"}] = publish_calls(100)
    end

    test "a user with only read roles gets no send (abuse case 1)" do
      start_world()
      page = page(publish_scope: nil, roles: ["viewer"])
      assert Publish.prepare(page, topic(), "on") == {:refused, :not_permitted}
      assert confirm(page, draft()) == {:refused, :not_permitted}
      assert publish_calls(100) == []
    end

    test "a value that is not a PublishScope permits nothing" do
      start_world()
      {:ok, access} = page().send_access.()

      for scope <- [nil, true, %Scope{roles: ["x"]}, ["#"], fn _topic -> true end] do
        page = page_with(fn -> {:ok, %{access | publish_scope: scope}} end)
        assert {:refused, reason} = confirm(page, draft())
        assert reason in [:not_permitted, :check_failed], inspect(scope)
      end

      assert publish_calls(100) == []
    end

    test "allowed_topics of the app env counts at each event" do
      start_world()
      page = page()
      assert {:ok, draft} = Publish.prepare(page, topic(), "on")
      publish = Application.get_env(:mqtt_lens, :publish)
      Application.put_env(:mqtt_lens, :publish, %{publish | allowed_topics: ["lab/test/b/set"]})
      assert confirm(page, draft) == {:refused, :topic_not_allowed}
      assert publish_calls(100) == []
    end
  end

  # --- P4.13: a check that raises or gets no answer ----------------------------------------

  describe "P4.13: check_failed" do
    for {name, fun} <- [
          {"raises", quote(do: fn -> raise "marker" end)},
          {"throws", quote(do: fn -> throw(:marker) end)},
          {"exits as Sessions does", quote(do: fn -> exit(:auth_sessions_timeout) end)},
          {"exits normally", quote(do: fn -> exit(:normal) end)},
          {"is killed", quote(do: fn -> Process.exit(self(), :kill) end)},
          {"gives nil", quote(do: fn -> nil end)},
          {"gives :ok", quote(do: fn -> :ok end)},
          {"gives no map", quote(do: fn -> {:ok, nil} end)},
          {"gives an empty map", quote(do: fn -> {:ok, %{}} end)},
          {"is no function", nil}
        ] do
      test "the read of the session #{name}" do
        world = start_world()
        page = page_with(unquote(fun))
        assert Publish.prepare(page, topic(), "on") == {:refused, :check_failed}
        assert confirm(page, draft()) == {:refused, :check_failed}
        assert publish_calls(100) == []

        assert [%{"stage" => "prepare"} = first, %{"stage" => "confirm"} = second] =
                 await_lines(world, 2)

        for line <- [first, second] do
          assert %{"event" => "publish_result", "reason" => "check_failed"} = line
          assert line["sub"] == "user-1"
        end
      end
    end

    for stage <- [:prepare, :confirm] do
      # The page waits at most 2 s for the checks. The other time is for a slow test machine.
      test "the read of the session gives no answer (#{stage})" do
        world = start_world()
        test = self()

        page =
          page_with(fn ->
            send(test, {:reader, self()})
            Process.sleep(:infinity)
          end)

        {time, result} = timed(fn -> run(unquote(stage), page) end)
        assert result == {:refused, :check_failed}
        assert time < 3_000
        assert_received {:reader, reader}
        assert wait_until(fn -> not Process.alive?(reader) end), "the reader still runs"
        assert publish_calls(100) == []
        assert [%{"reason" => "check_failed"}] = await_lines(world, 1)
      end

      test "a late answer gives no message to the caller (#{stage})" do
        start_world()
        page = page()

        slow =
          Map.put(page, :send_access, fn ->
            Process.sleep(2_300)
            page.send_access.()
          end)

        task =
          Task.async(fn ->
            result = run(unquote(stage), slow)
            Process.sleep(700)
            {result, Process.info(self(), :messages)}
          end)

        assert Task.await(task, 10_000) == {{:refused, :check_failed}, {:messages, []}}
        assert publish_calls(100) == []
      end

      test "the limit process does not run (#{stage}, P5.4)" do
        world = start_world(limits: :off)
        assert run(unquote(stage), page()) == {:refused, :check_failed}
        assert publish_calls(100) == []
        assert [%{"reason" => "check_failed"}] = await_lines(world, 1)
      end

      test "the limit process gives no answer (#{stage}, P5.4)" do
        world = start_world()
        :sys.suspend(world.limits)
        page = page()
        {time, result} = timed(fn -> run(unquote(stage), page) end)
        :sys.resume(world.limits)
        assert result == {:refused, :check_failed}
        assert time < 3_000
        assert publish_calls(100) == []
        assert [%{"reason" => "check_failed"}] = await_lines(world, 1)
      end
    end

    # Check 1 has its answer. Then the process stops or hangs, and check 8 gets none.
    for {name, action} <- [{"stops", :stop}, {"hangs", :hang}] do
      test "the limit process #{name} between check 1 and check 8" do
        world = start_world()
        page = page()

        broken =
          Map.put(page, :send_access, fn ->
            case unquote(action) do
              :stop -> Process.exit(world.limits, :kill)
              :hang -> :sys.suspend(world.limits)
            end

            wait_until(fn -> Limits.take_total(10) == :no_answer end)
            page.send_access.()
          end)

        assert confirm(broken, draft()) == {:refused, :check_failed}
        assert publish_calls(100) == []
        assert [%{"event" => "publish_result"}] = await_lines(world, 1)
      end
    end

    test "a wrong value in the app env is no permission" do
      start_world()
      page = page()
      publish = Application.get_env(:mqtt_lens, :publish)

      # In the term order a number is less than an atom: nil is no limit in a comparison.
      for change <- [
            %{allowed_topics: nil},
            %{allowed_topics: [nil]},
            %{max_payload_bytes: nil},
            %{max_payload_bytes: :infinity}
          ] do
        Application.put_env(:mqtt_lens, :publish, Map.merge(publish, change))
        assert Publish.prepare(page, topic(), "on") == {:refused, :check_failed}, inspect(change)
      end

      Application.put_env(:mqtt_lens, :publish, %{enabled: true})
      assert confirm(page, draft()) == {:refused, :check_failed}
      assert publish_calls(100) == []
    end

    test "a page with no user, or with missing keys" do
      start_world()

      for page <- [%{}, nil, %{page() | current_user: nil}, %{page() | current_user: %{}}] do
        assert Publish.prepare(page, topic(), "on") == {:refused, :check_failed}, inspect(page)
        assert confirm(page, draft()) == {:refused, :check_failed}, inspect(page)
      end

      assert publish_calls(100) == []
    end
  end

  defp run(:prepare, page), do: Publish.prepare(page, topic(), "on")
  defp run(:confirm, page), do: confirm(page, draft())

  # --- checks 9 to 11 ---------------------------------------------------------------------

  describe "checks 9 to 11" do
    # The deadline starts with the confirmation (P3.9). Each part is in its own limit.
    test "the deadline includes the time of the checks and of the audit line" do
      world = start_world(device: {:delay, 800})
      page = page()

      slow =
        Map.put(page, :send_access, fn ->
          Process.sleep(1_400)
          page.send_access.()
        end)

      assert confirm(slow, draft()) == {:refused, :expired}
      assert publish_calls(200) == []

      assert [%{"event" => "publish_start"} = start, %{"event" => "publish_result"} = result] =
               await_lines(world, 2)

      assert result["reason"] == "expired"
      assert result["send_id"] == start["send_id"]
    end

    test "a request that waits in the send process until the deadline is over" do
      world = start_world()
      page = page()
      :sys.suspend(world.publisher)
      task = Task.async(fn -> confirm(page, draft()) end)
      Process.sleep(2_200)
      :sys.resume(world.publisher)
      assert Task.await(task) == {:refused, :expired}
      assert publish_calls(200) == []
      assert [_start, %{"reason" => "expired"}] = await_lines(world, 2)
    end

    test "a connection that goes down after check 9 is not_connected, not unknown" do
      world = start_world(device: :stuck, publisher: [backoff: fn _attempt -> 60_000 end])
      page = page()
      task = Task.async(fn -> confirm(page, draft()) end)
      assert wait_until(fn -> length(lines(world)) == 1 end)
      Fake.exit_client(world.client, :closed)
      assert wait_until(fn -> MqttLens.Publisher.status() == :not_connected end)
      MqttLens.TestAuditDevice.release(world.device)

      assert Task.await(task) == {:refused, :not_connected}
      assert publish_calls(100) == []
      assert [_start, %{"reason" => "not_connected"}] = await_lines(world, 2)
    end

    # P4.12: the send process has its own copy of the list.
    test "the send process does not allow the topic" do
      config = MqttLens.PublisherSetup.publish_config(:option_a, allowed_topics: ["lab/b"])
      world = start_world(publisher: [publish: config])
      assert confirm(page(), draft()) == {:refused, :topic_not_allowed}
      assert publish_calls(100) == []
      assert [_start, %{"reason" => "topic_not_allowed"}] = await_lines(world, 2)
    end
  end
end
