defmodule MqttLens.AuditFailureTest do
  @moduledoc """
  `MqttLens.Audit` with a slow, a closed and a failing standard output (ml-orl.4, criteria 2,
  3 and 5). The interface is in `MqttLens.AuditTest`.

  Specs: features/publish.md (P6.4, P6.6, P6.7), architecture/threat-model.md (T17, T22, abuse
  cases 11 and 14), architecture/observability.md ("Audit of sending").

  The log event of a failure has level `:error` and the metadata `event: :publish_audit_failed`.
  Its text is `publish_audit_failed send_id=<32 hex digits> line=start` (or `line=result`). The
  metadata has no key `line` for this value: the Logger uses this key for the source line.
  """
  # The tests measure times and count processes and memory.
  use ExUnit.Case, async: false

  alias MqttLens.Audit
  alias MqttLens.TestAuditDevice, as: Device
  alias MqttLens.TestAuditLogEvents, as: LogEvents

  @moduletag :capture_log

  @secret String.duplicate("SECRET_KEY_BASE-au-", 4)
  @key :crypto.mac(:hmac, :sha256, @secret, "mqtt-lens publish audit payload_mac v1")
  @payload "SECRET_PAYLOAD-au-9b2e"
  @topic "lab/SECRET_TOPIC-au-77c0/set"
  @sub "SECRET_SUB-au-13aa"

  # P6.6: at most 1 s. The rest is for a slow test machine.
  @longest_ms 2_000

  setup do
    LogEvents.attach()
    on_exit(&LogEvents.detach/0)
  end

  defp start_audit(device, opts \\ []) do
    opts = [name: __MODULE__.Writer, device: device, secret_key_base: @secret] ++ opts
    start_supervised!({Audit, opts}, id: :audit, restart: :temporary)
  end

  defp device(mode), do: start_supervised!({Device, mode})

  defp closed_device do
    pid = Device.start()
    :ok = GenServer.stop(pid)
    pid
  end

  defp fields(changes \\ %{}) do
    Map.merge(
      %{
        send_id: Audit.new_send_id(),
        sub: @sub,
        session_ref: "a1b2c3d4e5f60718",
        roles: ["lab-tester"],
        topic: @topic,
        payload: @payload,
        stage: :confirm,
        anonymous: false,
        result: :sent,
        reason: nil
      },
      Map.new(changes)
    )
  end

  defp timed(fun) do
    {us, result} = :timer.tc(fun)
    {div(us, 1000), result}
  end

  # The one publish_audit_failed event of this send_id.
  defp assert_failure_event(send_id, line) do
    hex = Base.encode16(send_id, case: :lower)
    assert_receive {:log_event, %{meta: %{event: :publish_audit_failed}} = event}, 3_000

    assert event.level == :error
    assert LogEvents.text(event) == "publish_audit_failed send_id=#{hex} line=#{line}"
    refute_secrets(LogEvents.dump(event))
    refute_receive {:log_event, %{meta: %{event: :publish_audit_failed}}}, 100
  end

  # The payload, its hashes with no key, the key, the topic and the sub, in each usual form.
  defp refute_secrets(text) do
    hashes = Enum.map([:md5, :sha, :sha256, :sha512], &:crypto.hash(&1, @payload))

    for value <- [@payload, @secret, @key, @topic, @sub | hashes],
        shown <- [
          value,
          inspect(value, limit: :infinity),
          inspect(value, limit: :infinity, binaries: :as_binaries),
          Base.encode16(value, case: :lower),
          Base.encode16(value),
          Base.encode64(value, padding: false)
        ] do
      refute String.contains?(text, shown), "the text has a secret value: #{inspect(value)}"
    end
  end

  defp flush_log_events(events \\ []) do
    receive do
      {:log_event, event} -> flush_log_events([event | events])
    after
      200 -> Enum.reverse(events)
    end
  end

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("the condition did not become true")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  # --- criterion 2 --------------------------------------------------------------------------------

  describe "standard output gives an error (P6.6, P6.7)" do
    for {call, line} <- [publish_start: "start", publish_result: "result"] do
      test "#{call}: an error of the device" do
        audit = start_audit(device({:error, :enospc}))
        fields = fields()

        assert {ms, {:error, :audit_failed}} =
                 timed(fn -> apply(Audit, unquote(call), [fields, audit]) end)

        assert ms < @longest_ms
        assert_failure_event(fields.send_id, unquote(line))
      end

      test "#{call}: a closed device" do
        audit = start_audit(closed_device())
        fields = fields()

        assert {ms, {:error, :audit_failed}} =
                 timed(fn -> apply(Audit, unquote(call), [fields, audit]) end)

        assert ms < @longest_ms
        assert_failure_event(fields.send_id, unquote(line))
      end

      test "#{call}: no answer in 1 s" do
        device = device(:stuck)
        audit = start_audit(device)
        fields = fields()

        assert {ms, {:error, :audit_failed}} =
                 timed(fn -> apply(Audit, unquote(call), [fields, audit]) end)

        assert ms in 900..@longest_ms
        assert_failure_event(fields.send_id, unquote(line))

        # The line can come out later. No other line comes.
        Device.release(device)
        Process.sleep(100)
        assert length(Device.writes(device)) == 1
      end

      test "#{call}: the device stops while the writer waits" do
        device = Device.start(:stuck)
        audit = start_audit(device)
        fields = fields()
        task = Task.async(fn -> apply(Audit, unquote(call), [fields, audit]) end)
        wait_until(fn -> Device.writes(device) != [] end)
        Process.exit(device, :kill)

        assert Task.await(task, @longest_ms) == {:error, :audit_failed}
        assert_failure_event(fields.send_id, unquote(line))
      end

      test "#{call}: the writer does not run" do
        fields = fields()

        assert {ms, {:error, :audit_failed}} =
                 timed(fn -> apply(Audit, unquote(call), [fields, :no_audit_writer]) end)

        assert ms < @longest_ms
        assert_failure_event(fields.send_id, unquote(line))
      end

      test "#{call}: the writer is killed during the call" do
        device = device(:stuck)
        audit = start_audit(device)
        fields = fields()
        task = Task.async(fn -> apply(Audit, unquote(call), [fields, audit]) end)
        wait_until(fn -> Device.writes(device) != [] end)
        Process.exit(audit, :kill)

        assert Task.await(task, @longest_ms) == {:error, :audit_failed}
        assert_failure_event(fields.send_id, unquote(line))
      end

      test "#{call}: a value that cannot be in JSON" do
        device = device(:ok)
        audit = start_audit(device)
        fields = fields(sub: @sub <> <<0xFF>>)

        assert apply(Audit, unquote(call), [fields, audit]) == {:error, :audit_failed}
        assert_failure_event(fields.send_id, unquote(line))
        assert Device.writes(device) == []
        assert apply(Audit, unquote(call), [fields(), audit]) == :ok
      end
    end

    test "a rate_limited line that cannot be written gives the event, with line=result" do
      audit = start_audit(device({:error, :enospc}), rate_limited_window_ms: 100)
      fields = fields(result: :refused, reason: :rate_limited)
      assert Audit.publish_result(fields, audit) == :ok
      assert_failure_event(fields.send_id, "result")
    end

    test "a slow device that accepts the line in less than 1 s is no error" do
      audit = start_audit(device({:delay, 600}))
      assert Audit.publish_start(fields(), audit) == :ok
      refute_receive {:log_event, _}, 100
    end

    test "the writer works again after an error, and after a time with no answer" do
      device = device({:error, :eio})
      audit = start_audit(device)
      assert Audit.publish_start(fields(), audit) == {:error, :audit_failed}

      Device.set_mode(device, :stuck)
      assert Audit.publish_start(fields(), audit) == {:error, :audit_failed}

      Device.release(device)
      wait_until(fn -> Audit.publish_start(fields(), audit) == :ok end, 5)
    end

    test "a named device that comes back is used again" do
      name = __MODULE__.NamedDevice
      audit = start_audit(name)
      assert Audit.publish_start(fields(), audit) == {:error, :audit_failed}

      device = device(:ok)
      Process.register(device, name)
      assert Audit.publish_start(fields(), audit) == :ok
      assert length(Device.writes(device)) == 1
    end

    test "a late answer to an old line is not the answer to a new line" do
      device = device(:stuck)
      audit = start_audit(device)
      assert Audit.publish_start(fields(), audit) == {:error, :audit_failed}

      task = Task.async(fn -> Audit.publish_start(fields(), audit) end)
      Device.answer(device, :ok)

      wait_until(fn -> length(Device.writes(device)) >= 2 or not Process.alive?(task.pid) end)
      Device.answer(device, {:error, :enospc})
      assert Task.await(task, 3_000) == {:error, :audit_failed}
    end

    test "a late answer leaves no message in the mailbox of the caller" do
      device = device(:stuck)
      audit = start_audit(device)

      caller =
        Task.async(fn ->
          assert Audit.publish_start(fields(), audit) == {:error, :audit_failed}
          Device.release(device)
          Process.sleep(200)
          Process.info(self(), :messages)
        end)

      assert Task.await(caller) == {:messages, []}
    end
  end

  # --- criterion 3 --------------------------------------------------------------------------------

  describe "crash reports (P6.4, P6.10)" do
    test "the state of the writer shows no payload, key, topic and sub while a line waits" do
      device = device(:stuck)
      audit = start_audit(device)
      task = Task.async(fn -> Audit.publish_start(fields(), audit) end)
      wait_until(fn -> Device.writes(device) != [] end)

      status = inspect(:sys.get_status(audit), limit: :infinity, printable_limit: :infinity)
      refute_secrets(status)
      Task.await(task)
    end

    test "a crash of the writer logs no payload, no key, no topic and no sub" do
      device = device(:stuck)
      audit = start_audit(device)
      task = Task.async(fn -> Audit.publish_start(fields(), audit) end)
      wait_until(fn -> Device.writes(device) != [] end)

      :sys.terminate(audit, :audit_test_crash)
      assert Task.await(task, @longest_ms) == {:error, :audit_failed}

      events = flush_log_events()
      dumps = Enum.map(events, &LogEvents.dump/1)
      assert Enum.any?(dumps, &(&1 =~ "audit_test_crash")), "there is no crash report"
      Enum.each(dumps, &refute_secrets/1)
    end
  end

  # --- criterion 5 --------------------------------------------------------------------------------

  describe "a standard output that does not accept lines" do
    @callers 300
    # Requests that wait in the device: each one uses memory of the app.
    @most_requests 10
    @most_bytes 2_000_000

    defp timed_start(audit) do
      fields = fields(payload: :crypto.strong_rand_bytes(16_384))
      timed(fn -> Audit.publish_start(fields, audit) end)
    end

    defp blocked_round(audit) do
      results =
        1..@callers
        |> Enum.map(fn _ -> Task.async(fn -> timed_start(audit) end) end)
        |> Task.await_many(30_000)

      assert Enum.all?(results, fn {_ms, result} -> result == {:error, :audit_failed} end)
      {slowest, _result} = Enum.max(results)
      # The callers wait at the same time, not one after the other.
      assert slowest < @longest_ms + 1_000
    end

    defp assert_bounded(audit, device, processes) do
      # The writer answers, so it does not wait for the device.
      assert {:status, ^audit, _module, _items} = :sys.get_status(audit, 1_000)
      for _ <- 1..3, do: :erlang.garbage_collect(audit)

      info = Process.info(audit, [:memory, :message_queue_len, :binary])
      held = info[:binary] |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      assert info[:message_queue_len] <= 10
      assert info[:memory] + held < @most_bytes

      assert length(Device.writes(device)) <= @most_requests
      wait_until(fn -> length(Process.list()) <= processes + 20 end)
    end

    test "many events use a limited number of requests, processes and bytes" do
      device = device(:stuck)
      audit = start_audit(device)
      processes = length(Process.list())

      for _ <- 1..3 do
        blocked_round(audit)
        assert_bounded(audit, device, processes)
      end

      Device.release(device)
      wait_until(fn -> Audit.publish_start(fields(), audit) == :ok end, 5)
    end

    test "many rate_limited refusals of one user use a limited number of bytes" do
      device = device(:stuck)
      audit = start_audit(device, rate_limited_window_ms: 50)
      processes = length(Process.list())

      for _ <- 1..3_000 do
        payload = :crypto.strong_rand_bytes(16_384)
        fields = fields(result: :refused, reason: :rate_limited, payload: payload)
        assert Audit.publish_result(fields, audit) == :ok
      end

      assert_bounded(audit, device, processes)
    end
  end
end
