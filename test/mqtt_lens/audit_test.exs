defmodule MqttLens.AuditTest do
  @moduledoc """
  The audit lines of `MqttLens.Audit` (ml-orl.4, criteria 1, 3 and 4).

  Specs: features/publish.md (P6.1 to P6.5, P6.8, P6.10), architecture/threat-model.md (T17,
  T22, abuse case 12), architecture/observability.md ("Audit of sending").

  ## The interface

    * `start_link(opts)` and `child_spec(opts)`. Options: `:name` (default `MqttLens.Audit`),
      `:device` (default `:user`; a pid or a registered name that speaks the Erlang I/O
      protocol), `:secret_key_base` (default: the value of `MqttLensWeb.Endpoint`) and
      `:rate_limited_window_ms` (default 60 000).
    * `new_send_id()` gives 16 random bytes.
    * `publish_start(fields, server \\\\ MqttLens.Audit)` and
      `publish_result(fields, server \\\\ MqttLens.Audit)` give `:ok` or
      `{:error, :audit_failed}`. They never raise and never exit.
    * `fields` is a map with `send_id` (16 bytes), `sub`, `session_ref`, `roles`, `topic`,
      `payload` (a binary or `nil`), `stage` (`:prepare` or `:confirm`) and `anonymous`. The
      result also has `result` and `reason` (atoms, `reason` can be `nil`).

  The errors are in `MqttLens.AuditFailureTest`, the real standard output is in
  `MqttLens.AuditStdoutTest`.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MqttLens.Audit
  alias MqttLens.TestAuditDevice, as: Device

  @moduletag :capture_log

  # Not the default name: the application can have a writer with that name.
  @name __MODULE__.Writer

  @secret String.duplicate("audit-test-secret-", 4)
  @key_label "mqtt-lens publish audit payload_mac v1"
  @payload "SECRET_PAYLOAD-au-4d1f"

  @start_keys ~w(event send_id time sub session_ref roles topic size qos retain stage
                 payload_mac anonymous)
  @result_keys @start_keys ++ ~w(result reason)

  # The reasons of features/publish.md, section 4. `audit_failed` has no line (P6.6).
  @reasons [
    :draft_missing,
    :draft_expired,
    :sending_off,
    :session_ended,
    :window_closed,
    :topic_invalid,
    :payload_too_large,
    :not_permitted,
    :topic_not_allowed,
    :rate_limited_total,
    :not_connected,
    :expired,
    :check_failed
  ]

  # C0, DEL, C1, the Unicode property Default_Ignorable_Code_Point (Unicode 18.0.0, the list of
  # MqttLens.DisplayInvisibleTest) and the line and paragraph separators U+2028 and U+2029.
  @hidden_ranges [
    0x00..0x1F,
    0x7F..0x9F,
    0x00AD..0x00AD,
    0x034F..0x034F,
    0x061C..0x061C,
    0x115F..0x1160,
    0x17B4..0x17B5,
    0x180B..0x180F,
    0x200B..0x200F,
    0x2028..0x202E,
    0x2060..0x206F,
    0x3164..0x3164,
    0xFE00..0xFE0F,
    0xFEFF..0xFEFF,
    0xFFA0..0xFFA0,
    0xFFF0..0xFFF8,
    0x1BCA0..0x1BCA3,
    0x1D173..0x1D17A,
    0xE0000..0xE0FFF
  ]
  @hidden @hidden_ranges |> Enum.flat_map(&Enum.to_list/1) |> MapSet.new()

  @false_line ~s(x","result":"sent"}\n{"event":"publish_result","sub":"other","result":"sent"}\r\n)

  defp start_audit(opts \\ []) do
    {mode, opts} = Keyword.pop(opts, :mode, :ok)
    device = start_supervised!({Device, mode})
    opts = [name: @name, device: device, secret_key_base: @secret] ++ opts
    {start_supervised!({Audit, opts}, id: :audit, restart: :temporary), device}
  end

  defp fields(changes \\ %{}) do
    Map.merge(
      %{
        send_id: Audit.new_send_id(),
        sub: "user-1",
        session_ref: "a1b2c3d4e5f60718",
        roles: ["lab-tester", "viewer"],
        topic: "lab/test/1/set",
        payload: @payload,
        stage: :confirm,
        anonymous: false
      },
      Map.new(changes)
    )
  end

  defp result_fields(changes \\ %{}),
    do: %{result: :sent, reason: nil} |> fields() |> Map.merge(Map.new(changes))

  defp refused(reason, changes \\ %{}),
    do: %{result: :refused, reason: reason} |> Map.merge(Map.new(changes)) |> result_fields()

  # Each write is one whole line and one JSON object.
  defp decode_line(write) do
    assert String.ends_with?(write, "\n"), "the write is not a whole line: #{inspect(write)}"
    line = binary_part(write, 0, byte_size(write) - 1)
    assert String.valid?(line)

    hidden = for <<cp::utf8 <- line>>, cp in @hidden, do: cp
    assert hidden == [], "the line has characters that are not escaped: #{inspect(hidden)}"

    assert {:ok, %{} = object} = JSON.decode(line)
    object
  end

  defp lines(device), do: device |> Device.writes() |> Enum.map(&decode_line/1)

  defp only_line(device) do
    assert [line] = lines(device)
    line
  end

  defp expected_mac(send_id, payload, secret \\ @secret) do
    key = :crypto.mac(:hmac, :sha256, secret, @key_label)
    :hmac |> :crypto.mac(:sha256, key, send_id <> payload) |> Base.encode16(case: :lower)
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

  # --- P6.1 and P6.2 ----------------------------------------------------------------------------

  describe "the fields (P6.1, P6.2)" do
    test "publish_start writes one line with exactly the fields of the spec" do
      {audit, device} = start_audit()
      fields = fields()
      before = DateTime.utc_now(:millisecond)

      assert Audit.publish_start(fields, audit) == :ok

      line = only_line(device)
      assert Enum.sort(Map.keys(line)) == Enum.sort(@start_keys)

      assert %{
               "event" => "publish_start",
               "sub" => "user-1",
               "session_ref" => "a1b2c3d4e5f60718",
               "roles" => ["lab-tester", "viewer"],
               "topic" => "lab/test/1/set",
               "qos" => 0,
               "retain" => false,
               "stage" => "confirm",
               "anonymous" => false
             } = line

      assert line["size"] == byte_size(@payload)
      assert line["send_id"] == Base.encode16(fields.send_id, case: :lower)

      assert line["time"] =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/
      assert {:ok, time, 0} = DateTime.from_iso8601(line["time"])
      refute DateTime.before?(time, before)
      refute DateTime.after?(time, DateTime.utc_now())
    end

    test "publish_result writes one line with exactly the fields of the spec" do
      {audit, device} = start_audit()

      assert Audit.publish_result(result_fields(anonymous: true), audit) == :ok

      line = only_line(device)
      assert Enum.sort(Map.keys(line)) == Enum.sort(@result_keys)
      assert %{"event" => "publish_result", "result" => "sent", "reason" => nil} = line
      assert line["anonymous"] == true
    end

    test "the two lines of one send have the same send_id" do
      {audit, device} = start_audit()
      fields = fields()

      assert Audit.publish_start(fields, audit) == :ok

      assert Audit.publish_result(Map.merge(fields, %{result: :unknown, reason: nil}), audit) ==
               :ok

      assert [
               %{"event" => "publish_start", "send_id" => id},
               %{"event" => "publish_result", "send_id" => id, "result" => "unknown"} = result
             ] = lines(device)

      assert result["reason"] == nil
    end

    test "each refusal has its own line with its reason" do
      {audit, device} = start_audit()
      for reason <- @reasons, do: assert(Audit.publish_result(refused(reason), audit) == :ok)

      lines = lines(device)
      assert Enum.map(lines, & &1["reason"]) == Enum.map(@reasons, &Atom.to_string/1)
      assert Enum.all?(lines, &(&1["result"] == "refused"))
      assert Enum.all?(lines, &(Enum.sort(Map.keys(&1)) == Enum.sort(@result_keys)))
    end

    test "equal refusals of one user do not share a line" do
      {audit, device} = start_audit()
      for _ <- 1..5, do: assert(Audit.publish_result(refused(:not_permitted), audit) == :ok)
      assert length(lines(device)) == 5
    end

    test "the stage prepare is in the line" do
      {audit, device} = start_audit()
      assert Audit.publish_result(refused(:window_closed, stage: :prepare), audit) == :ok
      assert only_line(device)["stage"] == "prepare"
    end

    test "with no draft, topic, size and payload_mac are null" do
      {audit, device} = start_audit()
      assert Audit.publish_result(refused(:draft_missing, topic: nil, payload: nil), audit) == :ok

      line = only_line(device)
      assert Enum.sort(Map.keys(line)) == Enum.sort(@result_keys)
      assert %{"topic" => nil, "size" => nil, "payload_mac" => nil} = line
    end

    test "an empty payload is a payload: size 0 and a payload_mac" do
      {audit, device} = start_audit()
      fields = fields(payload: "")
      assert Audit.publish_start(fields, audit) == :ok

      line = only_line(device)
      assert line["size"] == 0
      assert line["payload_mac"] == expected_mac(fields.send_id, "")
    end

    test "only refused has a reason, and the reason comes from the fixed list" do
      {audit, device} = start_audit()

      for bad <- [
            %{result: :refused, reason: nil},
            %{result: :refused, reason: @payload},
            %{result: :refused, reason: :not_in_the_list},
            %{result: :sent, reason: :expired},
            %{result: :unknown, reason: :check_failed},
            %{result: :delivered, reason: nil}
          ] do
        assert {bad, Audit.publish_result(result_fields(bad), audit)} ==
                 {bad, {:error, :audit_failed}}
      end

      assert Device.writes(device) == []
    end

    test "new_send_id gives a new value of 128 bits each time" do
      ids = for _ <- 1..100, do: Audit.new_send_id()
      assert Enum.all?(ids, &(byte_size(&1) == 16))
      assert length(Enum.uniq(ids)) == 100
    end
  end

  # --- P6.3 -------------------------------------------------------------------------------------

  describe "the topic (P6.3)" do
    test "a topic that is not valid (P4.1) is null, and the line is there" do
      {audit, device} = start_audit()

      topics = [
        "",
        "lab/+/set",
        "lab/#",
        "$SYS/broker",
        "lab/a\nb",
        "lab/a\u200Bb",
        "lab/a\uFE0Fb",
        "lab/" <> <<0xFF>>,
        @false_line,
        String.duplicate("t", 1025)
      ]

      for topic <- topics do
        assert Audit.publish_result(refused(:topic_invalid, topic: topic), audit) == :ok
      end

      lines = lines(device)
      assert length(lines) == length(topics)
      assert Enum.map(lines, & &1["topic"]) == Enum.map(topics, fn _ -> nil end)
    end

    test "a valid topic is exact, also with visible non-ASCII characters and 1 024 bytes" do
      {audit, device} = start_audit()

      topics = [
        "lab/Θερμοκρασία/größe",
        "lab/\"quoted\"\\x/{}",
        "lab/ two  spaces ",
        "lab/😀",
        String.duplicate("t", 1024)
      ]

      for topic <- topics, do: assert(Audit.publish_start(fields(topic: topic), audit) == :ok)
      assert Enum.map(lines(device), & &1["topic"]) == topics
    end
  end

  # --- P6.5, criterion 3 ------------------------------------------------------------------------

  describe "one event is one line (P6.5, abuse case 12)" do
    test "a line break and JSON text in sub, role and session_ref make no false line" do
      {audit, device} = start_audit()

      fields = result_fields(sub: @false_line, roles: [@false_line], session_ref: @false_line)
      assert Audit.publish_result(fields, audit) == :ok

      line = only_line(device)
      assert line["sub"] == @false_line
      assert line["roles"] == [@false_line]
      assert line["session_ref"] == @false_line
      assert Enum.sort(Map.keys(line)) == Enum.sort(@result_keys)
    end

    test "each control and each invisible character is escaped, and the value is exact" do
      {audit, device} = start_audit()

      for chunk <- @hidden |> Enum.sort() |> Enum.chunk_every(500) do
        sub = "a" <> List.to_string(chunk) <> "b"
        assert Audit.publish_start(fields(sub: sub), audit) == :ok
        assert device |> lines() |> List.last() |> Map.fetch!("sub") == sub
      end
    end

    property "each sub and each topic gives one whole line with the exact sub" do
      {audit, device} = start_audit()

      text =
        [
          {4, StreamData.member_of(Enum.to_list(@hidden))},
          {3, StreamData.member_of(~c"\"\\{}[]:,/+#$ ")},
          {3, StreamData.integer(0x20..0x7E)},
          {1, StreamData.member_of([0xE9, 0x3B8, 0xFFFD, 0x1F600, 0x10FFFF])}
        ]
        |> StreamData.frequency()
        |> StreamData.list_of(max_length: 40)
        |> StreamData.map(&List.to_string/1)

      check all(sub <- text, topic <- text, max_runs: 100) do
        count = length(Device.writes(device))
        assert Audit.publish_result(result_fields(sub: sub, topic: topic), audit) == :ok

        assert [write] = device |> Device.writes() |> Enum.drop(count)
        line = decode_line(write)
        assert line["sub"] == sub
        assert line["topic"] in [topic, nil]
      end
    end

    test "events at the same time do not mix their lines" do
      {audit, device} = start_audit(mode: {:delay, 5})

      results =
        1..30
        |> Enum.map(fn n ->
          Task.async(fn -> Audit.publish_start(fields(sub: "user-#{n}"), audit) end)
        end)
        |> Task.await_many(10_000)

      assert Enum.uniq(results) == [:ok]

      subs = device |> lines() |> Enum.map(& &1["sub"]) |> Enum.sort()
      assert subs == Enum.sort(for n <- 1..30, do: "user-#{n}")
    end
  end

  # --- P6.4, criterion 4 ------------------------------------------------------------------------

  describe "payload_mac (P6.4)" do
    test "it is the HMAC-SHA-256 over the send_id and then the payload, with the derived key" do
      {audit, device} = start_audit()
      fields = fields(payload: <<"on", 0, 0xFF>>)
      assert Audit.publish_start(fields, audit) == :ok
      assert only_line(device)["payload_mac"] == expected_mac(fields.send_id, fields.payload)
    end

    test "two equal payloads have different values" do
      {audit, device} = start_audit()
      for _ <- 1..2, do: assert(Audit.publish_result(result_fields(), audit) == :ok)
      assert [%{"payload_mac" => first}, %{"payload_mac" => second}] = lines(device)
      assert first != second
    end

    test "the two lines of one send have the same value" do
      {audit, device} = start_audit()
      fields = result_fields()
      assert Audit.publish_start(fields, audit) == :ok
      assert Audit.publish_result(fields, audit) == :ok
      assert [%{"payload_mac" => mac}, %{"payload_mac" => mac}] = lines(device)
    end

    test "with no option, the key comes from secret_key_base of the endpoint" do
      device = start_supervised!({Device, :ok})
      audit = start_supervised!({Audit, name: @name, device: device})
      fields = fields()
      assert Audit.publish_start(fields, audit) == :ok

      base = MqttLensWeb.Endpoint.config(:secret_key_base)
      assert only_line(device)["payload_mac"] == expected_mac(fields.send_id, @payload, base)
    end

    test "with no secret or a short secret the writer does not start" do
      Process.flag(:trap_exit, true)

      for secret <- [nil, "", String.duplicate("x", 63)] do
        opts = [name: @name, device: self(), secret_key_base: secret]
        assert {:error, _reason} = Audit.start_link(opts)
      end
    end

    test "the payload and a hash with no key are not in the line" do
      {audit, device} = start_audit()
      fields = result_fields()
      assert Audit.publish_start(fields, audit) == :ok
      assert Audit.publish_result(fields, audit) == :ok
      written = device |> Device.writes() |> Enum.join()

      for text <- [@payload, fields.send_id <> @payload],
          value <- [text | Enum.map([:md5, :sha, :sha256, :sha512], &:crypto.hash(&1, text))],
          shown <- [
            value,
            Base.encode16(value, case: :lower),
            Base.encode16(value),
            Base.encode64(value, padding: false),
            Base.url_encode64(value, padding: false)
          ] do
        refute String.contains?(written, shown)
      end

      refute written =~ @secret
    end
  end

  # --- P6.8 -------------------------------------------------------------------------------------

  describe "rate_limited refusals (P6.8)" do
    @window 300

    defp counts(device, sub) do
      for %{"sub" => ^sub} = line <- lines(device), do: line["count"]
    end

    test "one user gets one line at the end of the window, with the number of refusals" do
      {audit, device} = start_audit(rate_limited_window_ms: @window)
      ids = for _ <- 1..7, do: Audit.new_send_id()

      for id <- ids do
        assert Audit.publish_result(refused(:rate_limited, send_id: id), audit) == :ok
      end

      for _ <- 1..3 do
        assert Audit.publish_result(refused(:rate_limited, sub: "user-2"), audit) == :ok
      end

      wait_until(fn -> length(Device.writes(device)) >= 2 end)
      Process.sleep(@window * 2)

      assert counts(device, "user-1") == [7]
      assert counts(device, "user-2") == [3]

      [line] = for %{"sub" => "user-1"} = line <- lines(device), do: line
      assert Enum.sort(Map.keys(line)) == Enum.sort(["count" | @result_keys])

      assert %{"event" => "publish_result", "result" => "refused", "reason" => "rate_limited"} =
               line

      assert line["send_id"] == Base.encode16(hd(ids), case: :lower)
    end

    test "two sessions of one user share the line" do
      {audit, device} = start_audit(rate_limited_window_ms: @window)

      for ref <- ["aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"] do
        assert Audit.publish_result(refused(:rate_limited, session_ref: ref), audit) == :ok
      end

      wait_until(fn -> Device.writes(device) != [] end)
      Process.sleep(@window * 2)
      assert counts(device, "user-1") == [2]
    end

    test "many refusals over some windows: at most one line per window, and each one counts" do
      {audit, device} = start_audit(rate_limited_window_ms: @window)

      for _ <- 1..100 do
        assert Audit.publish_result(refused(:rate_limited), audit) == :ok
        Process.sleep(10)
      end

      wait_until(fn -> device |> counts("user-1") |> Enum.sum() >= 100 end)
      assert device |> counts("user-1") |> Enum.sum() == 100

      times = device |> Device.timed_writes() |> Enum.map(&elem(&1, 0))
      assert length(times) >= 2

      for [first, second] <- Enum.chunk_every(times, 2, 1, :discard) do
        # 50 ms for the clocks and the message to the device.
        assert second - first >= @window - 50
      end
    end

    test "the default window is one minute, and the other lines do not wait for it" do
      {audit, device} = start_audit()
      for _ <- 1..20, do: assert(Audit.publish_result(refused(:rate_limited), audit) == :ok)
      assert Audit.publish_result(refused(:expired), audit) == :ok

      Process.sleep(1_500)
      assert only_line(device)["reason"] == "expired"
    end

    test "a stop of the writer writes the refusals that wait" do
      {audit, device} = start_audit()
      for _ <- 1..5, do: assert(Audit.publish_result(refused(:rate_limited), audit) == :ok)

      # As the supervisor does it at the end of the application.
      :ok = stop_supervised(:audit)

      assert only_line(device)["count"] == 5
    end
  end

  # --- P6.10 ------------------------------------------------------------------------------------

  test "the parameter filter of Phoenix hides the payload (P6.10)" do
    params = %{"topic" => "lab/1", "payload" => @payload, "nested" => %{"payload" => @payload}}

    assert Phoenix.Logger.filter_values(params) ==
             %{
               "topic" => "lab/1",
               "payload" => "[FILTERED]",
               "nested" => %{"payload" => "[FILTERED]"}
             }
  end
end
