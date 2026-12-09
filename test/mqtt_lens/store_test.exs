defmodule MqttLens.StoreTest do
  @moduledoc """
  Functional tests of `MqttLens.Store` (ml-mna.3, criteria 1-5, 7d, 9, 9a, 9b, 9c).

  Specs: architecture/supervision-tree.md ("Store", "Timeout and restart
  behavior", "Crash reports (T17)"), architecture/resource-safety.md ("Store
  limits (T6)", "Byte budget rules", "Startup checks of the limits",
  "Process limits", "Telemetry events").

  Contract under test:

    * `Store.start_link/1` takes the `[limits]` keys as options (spec defaults
      for a missing key) and a `:name` option. The tests start the store with
      `start_supervised/1` and the name `MqttLens.Store`, so the reads
      (`topics/0`, `last/1`, `history/1`, `stats/0`) find its tables.
    * `put/1` returns `{:ok, seq}` or `{:dropped, :max_topics}`.
    * The cost of one history entry is `overhead_bytes + topic + stored
      payload`; the cost of one topic row is `overhead_bytes + topic`.
      `Store.overhead_bytes/0` is 640.
    * Criterion 9c makes the Store crash with a call that no `handle_call`
      clause matches. Thus the Store must not have a catch-all `handle_call`.

  The tests are not async: the Store has a registered name and named tables.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MqttLens.Store

  @name MqttLens.Store
  @overhead 640
  @default_budget 268_435_456

  @entry_fields [
    :evicted,
    :payload,
    :qos,
    :received_at,
    :retain,
    :seq,
    :size,
    :topic,
    :truncated
  ]

  # --- helpers --------------------------------------------------------------

  defp start_store(opts \\ []) do
    start_supervised!({Store, Keyword.put_new(opts, :name, @name)})
  end

  defp put(topic, payload, opts \\ []) do
    Store.put(%{
      topic: topic,
      payload: payload,
      retain: Keyword.get(opts, :retain, false),
      qos: Keyword.get(opts, :qos, 0)
    })
  end

  defp entry_struct, do: MqttLens.Store.Entry

  defp entry_cost(entry) do
    payload_bytes = if is_binary(entry.payload), do: byte_size(entry.payload), else: 0
    @overhead + byte_size(entry.topic) + payload_bytes
  end

  defp counted_total do
    Enum.reduce(Store.topics(), 0, fn topic, acc ->
      acc + @overhead + byte_size(topic) +
        Enum.reduce(Store.history(topic), 0, fn e, a -> a + entry_cost(e) end)
    end)
  end

  def handle_telemetry(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry, event, measurements, metadata})
  end

  defp attach_telemetry(events) do
    id = "store-test-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_telemetry/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    id
  end

  # --- criterion 1 ----------------------------------------------------------

  describe "criterion 1: put/1 and the read shapes" do
    test "Entry has exactly the spec fields" do
      fields =
        entry_struct()
        |> struct()
        |> Map.from_struct()
        |> Map.keys()
        |> Enum.sort()

      assert fields == @entry_fields
    end

    test "Store.overhead_bytes/0 is 640" do
      assert Store.overhead_bytes() == 640
    end

    test "put/1 returns {:ok, seq} with a strictly growing positive seq" do
      start_store()

      seqs =
        for i <- 1..20 do
          assert {:ok, seq} = put("s/#{rem(i, 3)}", "p#{i}")
          assert is_integer(seq) and seq > 0
          seq
        end

      assert seqs == Enum.sort(seqs)
      assert seqs == Enum.uniq(seqs)
    end

    test "last/1, history/1, topics/0 and stats/0 return the spec shapes" do
      start_store()
      before_ms = System.system_time(:millisecond)

      assert {:ok, s1} = put("b/topic", "one", retain: true, qos: 1)
      assert {:ok, s2} = put("a/topic", "two", retain: false, qos: 0)
      assert {:ok, s3} = put("b/topic", "three", retain: false, qos: 2)
      after_ms = System.system_time(:millisecond)

      assert Store.topics() == ["a/topic", "b/topic"]

      last = Store.last("b/topic")
      assert last.__struct__ == entry_struct()
      assert last.topic == "b/topic"
      assert last.payload == "three"
      assert last.size == 5
      assert last.truncated == false
      assert last.evicted == false
      assert last.retain == false
      assert last.qos == 2
      assert last.seq == s3
      assert is_integer(last.received_at)
      assert last.received_at >= before_ms and last.received_at <= after_ms

      assert [newest, oldest] = Store.history("b/topic")
      assert newest.seq == s3
      assert oldest.seq == s1
      assert oldest.payload == "one"
      assert oldest.retain == true
      assert oldest.qos == 1

      assert [%{seq: ^s2, payload: "two"}] = Store.history("a/topic")

      assert Store.last("no/such/topic") == nil
      assert Store.history("no/such/topic") == []

      stats = Store.stats()
      assert is_map(stats)
      assert stats.topics == 2
      assert stats.entries == 3
      assert stats.byte_budget == @default_budget

      # 2 topic rows + 3 history entries
      expected =
        2 * @overhead + byte_size("a/topic") + byte_size("b/topic") +
          (@overhead + 7 + 3) + (@overhead + 7 + 3) + (@overhead + 7 + 5)

      assert stats.bytes == expected
      assert stats.bytes == counted_total()
    end

    test "the Store process sets :message_queue_data to :off_heap" do
      pid = start_store()
      assert Process.info(pid, :message_queue_data) == {:message_queue_data, :off_heap}
    end
  end

  # --- criterion 2 ----------------------------------------------------------

  describe "criterion 2: history_per_topic" do
    test "60 puts with limit 50 keep the newest 50 entries" do
      start_store(history_per_topic: 50)

      seqs =
        for i <- 1..60 do
          {:ok, seq} = put("h/one", "m#{i}")
          seq
        end

      history = Store.history("h/one")
      assert length(history) == 50
      assert Enum.map(history, & &1.payload) == Enum.map(60..11//-1, &"m#{&1}")
      assert Enum.map(history, & &1.seq) == seqs |> Enum.drop(10) |> Enum.reverse()

      stats = Store.stats()
      assert stats.entries == 50
      assert stats.bytes == counted_total()
    end
  end

  # --- criterion 3 ----------------------------------------------------------

  describe "criterion 3: payload cut" do
    test "a payload above max_payload_bytes is cut, size keeps the original size" do
      start_store(max_payload_bytes: 1_024)
      payload = :crypto.strong_rand_bytes(3_000)

      assert {:ok, _} = put("cut/big", payload)
      entry = Store.last("cut/big")
      assert entry.payload == binary_part(payload, 0, 1_024)
      assert byte_size(entry.payload) == 1_024
      assert entry.size == 3_000
      assert entry.truncated == true
      assert entry.evicted == false

      assert Store.stats().bytes == counted_total()
    end

    test "a payload at max_payload_bytes is not cut" do
      start_store(max_payload_bytes: 1_024)
      payload = :crypto.strong_rand_bytes(1_024)

      assert {:ok, _} = put("cut/exact", payload)
      entry = Store.last("cut/exact")
      assert entry.payload == payload
      assert entry.size == 1_024
      assert entry.truncated == false
    end
  end

  # --- criterion 4 ----------------------------------------------------------

  describe "criterion 4: max_topics" do
    test "the 101st new topic is dropped with one telemetry event; a known topic is stored" do
      start_store(max_topics: 100)

      for i <- 1..100 do
        assert {:ok, _} = put("mt/#{i}", "x")
      end

      attach_telemetry([[:mqtt_lens, :ingest, :dropped]])

      assert put("mt/101", "x") == {:dropped, :max_topics}

      assert_receive {:telemetry, [:mqtt_lens, :ingest, :dropped], measurements,
                      %{reason: :max_topics}}

      assert measurements.count == 1
      refute_receive {:telemetry, [:mqtt_lens, :ingest, :dropped], _, _}, 50

      assert {:ok, _} = put("mt/1", "again")
      assert Store.last("mt/1").payload == "again"
      refute_receive {:telemetry, [:mqtt_lens, :ingest, :dropped], _, _}, 50

      assert length(Store.topics()) == 100
      refute "mt/101" in Store.topics()
      assert Store.last("mt/101") == nil
      assert Store.stats().topics == 100
    end
  end

  # --- criterion 5 ----------------------------------------------------------

  describe "criterion 5: binary copy" do
    test "sub-binaries of a 10 MiB binary are stored as copies" do
      start_store()
      # 100 bytes: a slice of 64 bytes or less is a heap binary (a copy) at once.
      prefix = "sensors/room1/" <> String.duplicate("t", 86)
      assert byte_size(prefix) == 100
      big = prefix <> :crypto.strong_rand_bytes(10 * 1_024 * 1_024)
      topic = binary_part(big, 0, byte_size(prefix))
      payload = binary_part(big, 1_000, 100_000)

      assert :binary.referenced_byte_size(topic) > byte_size(topic)
      assert :binary.referenced_byte_size(payload) > byte_size(payload)

      assert {:ok, _} = put(topic, payload)

      entry = Store.last(prefix)
      assert entry.payload == payload
      assert :binary.referenced_byte_size(entry.topic) == byte_size(entry.topic)
      assert :binary.referenced_byte_size(entry.payload) == byte_size(entry.payload)

      [hist] = Store.history(prefix)
      assert :binary.referenced_byte_size(hist.topic) == byte_size(hist.topic)
      assert :binary.referenced_byte_size(hist.payload) == byte_size(hist.payload)

      [listed] = Store.topics()
      assert listed == prefix
      assert :binary.referenced_byte_size(listed) == byte_size(listed)
    end
  end

  # --- criterion 7d ---------------------------------------------------------

  describe "criterion 7d: init/1 floor check" do
    @floor_limits [max_topics: 1_000, max_topic_bytes: 1_024, max_payload_bytes: 262_144]

    test "a budget one byte below the floor fails, the floor itself starts" do
      opts = [{:name, @name}, {:byte_budget, 3_591_807} | @floor_limits]

      assert {:error, {{:store_floor, 3_591_808, 3_591_807}, _child_info}} =
               start_supervised({Store, opts})

      assert Process.whereis(@name) == nil
      assert Process.alive?(self())

      opts = [{:name, @name}, {:byte_budget, 3_591_808} | @floor_limits]
      assert {:ok, pid} = start_supervised({Store, opts})
      assert is_pid(pid)
      assert Process.whereis(@name) == pid
      assert Store.overhead_bytes() == 640
    end
  end

  # --- criterion 9 ----------------------------------------------------------

  describe "criterion 9: reads" do
    test "reads with a non-binary topic return nil or [] and do not raise" do
      start_store()
      assert {:ok, _} = put("r/a", "x")

      for bad <- [nil, :atom, 123, 1.5, ~c"r/a", ["r/a"], {"r/a"}, %{topic: "r/a"}] do
        assert Store.last(bad) == nil
        assert Store.history(bad) == []
      end
    end

    test "reads work while the Store process is suspended" do
      pid = start_store()
      assert {:ok, seq} = put("r/a", "x")
      assert {:ok, _} = put("r/b", "y")

      :ok = :sys.suspend(pid)

      try do
        task =
          Task.async(fn ->
            {Store.topics(), Store.last("r/a"), Store.history("r/a"), Store.stats()}
          end)

        assert {:ok, {topics, last, history, stats}} =
                 Task.yield(task, 2_000) || Task.shutdown(task)

        assert topics == ["r/a", "r/b"]
        assert last.seq == seq
        assert [%{seq: ^seq}] = history
        assert stats.topics == 2
        assert stats.entries == 2
      after
        :sys.resume(pid)
      end
    end
  end

  # --- criterion 9a ---------------------------------------------------------

  describe "criterion 9a: reads after the Store stops" do
    test "reads return empty values and do not raise" do
      start_store()
      assert {:ok, _} = put("gone/a", "x")
      :ok = stop_supervised(Store)
      assert Process.whereis(@name) == nil

      assert Store.topics() == []
      assert Store.last("gone/a") == nil
      assert Store.history("gone/a") == []
      assert Store.last(:not_binary) == nil
      assert Store.history(:not_binary) == []

      stats = Store.stats()
      assert is_map(stats)
      assert stats.topics == 0
      assert stats.entries == 0
      assert stats.bytes == 0
    end

    test "reads before any Store has started do not raise" do
      assert Process.whereis(@name) == nil
      assert Store.topics() == []
      assert Store.last("x") == nil
      assert Store.history("x") == []
      assert %{topics: 0, entries: 0, bytes: 0} = Store.stats()
    end
  end

  # --- criterion 9b ---------------------------------------------------------

  describe "criterion 9b: seq over a restart" do
    test "the first seq after a restart is bigger than the last seq before it" do
      start_store()

      last_before =
        Enum.reduce(1..10, 0, fn i, _ ->
          {:ok, seq} = put("seq/#{i}", "x")
          seq
        end)

      :ok = stop_supervised(Store)
      start_store()

      assert Store.topics() == []
      assert {:ok, first_after} = put("seq/1", "y")
      assert first_after > last_before
    end
  end

  # --- criterion 9c ---------------------------------------------------------

  @known_topics ["kt9c/alpha/SECRET-TOPIC-ONE", "kt9c/beta/SECRET-TOPIC-TWO"]
  @known_payloads ["kp9c-SECRET-PAYLOAD-ONE", "kp9c-SECRET-PAYLOAD-TWO"]
  @crash_topic "kt9c/crash/SECRET-TOPIC-CRASH"
  @crash_payload "kp9c-SECRET-PAYLOAD-CRASH"

  defp secrets, do: @known_topics ++ @known_payloads ++ [@crash_topic, @crash_payload]

  defp refute_secrets(text) do
    for s <- secrets() do
      refute String.contains?(text, s), "found #{inspect(s)} in:\n#{text}"
    end
  end

  defp put_known do
    for t <- @known_topics, p <- @known_payloads do
      assert {:ok, _} = put(t, p)
    end
  end

  describe "criterion 9c: crash report (T17)" do
    test ":sys.get_status/1 of a running Store shows no topic and no payload" do
      pid = start_store()
      put_known()

      status = :sys.get_status(pid)
      refute_secrets(inspect(status, limit: :infinity, printable_limit: :infinity))
    end

    test "a crash log has the crash line and no topic and no payload" do
      pid = start_store()
      put_known()
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          assert {_, _} =
                   catch_exit(GenServer.call(pid, {:no_such_call, @crash_topic, @crash_payload}))

          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
        end)

      assert log =~ "terminating"
      refute_secrets(log)
    end

    test "format_status/1 does not raise for a state that is not the Store struct" do
      for state <- [nil, :garbage, %{}, %{topic: @crash_topic}, {:state, @crash_payload}] do
        status = %{
          state: state,
          message: {:put, %{topic: @crash_topic, payload: @crash_payload, retain: false, qos: 0}},
          reason: :normal,
          log: [],
          name: @name
        }

        result = Store.format_status(status)
        assert is_map(result)
        refute_secrets(inspect(result, limit: :infinity, printable_limit: :infinity))
      end
    end
  end
end
