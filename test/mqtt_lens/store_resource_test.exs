defmodule MqttLens.StoreResourceTest do
  @moduledoc """
  Resource tests of `MqttLens.Store` (ml-mna.3, criteria 6, 6a, 7, 7a, 7b,
  7c, 7e, 8).

  Specs: architecture/resource-safety.md ("Byte budget rules", "Eviction
  index", "Startup checks of the limits", "Store tests", "Atom safety",
  "Telemetry events", concern 6).

  Each store in this file has limits that pass startup check 1 with
  `overhead_bytes` 640. All topics have at most `max_topic_bytes` bytes.

  If a measurement in 7a or 7c fails, the test does not change: the
  implementer reports it and the owner decides (resource-safety.md concern 6).

  The tests are not async: the Store has a registered name and named tables,
  and 7, 7a and 7c measure node-wide memory.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Store

  @moduletag timeout: 600_000

  @name MqttLens.Store
  @overhead 640

  # --- helpers --------------------------------------------------------------

  defp start_store(opts) do
    start_supervised!({Store, Keyword.put_new(opts, :name, @name)})
  end

  defp put(topic, payload) do
    Store.put(%{topic: topic, payload: payload, retain: false, qos: 0})
  end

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

  # Bytes of all ETS tables that the Store process owns (also the eviction indexes).
  defp store_ets_bytes(pid) do
    word = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.filter(fn t -> :ets.info(t, :owner) == pid end)
    |> Enum.map(fn t -> :ets.info(t, :memory) end)
    |> Enum.filter(&is_integer/1)
    |> Enum.sum()
    |> Kernel.*(word)
  end

  defp gc(pids) do
    for pid <- pids, do: :erlang.garbage_collect(pid)
    :ok
  end

  def send_evicted(_event, measurements, metadata, test_pid) do
    send(test_pid, {:evicted, metadata.kind, measurements.entries, measurements.bytes})
  end

  def count_evicted(_event, measurements, _metadata, counter) do
    :counters.add(counter, 1, measurements.entries)
  end

  defp attach(handler, config) do
    id = "store-resource-test-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(id, [:mqtt_lens, :store, :evicted], handler, config)
    on_exit(fn -> :telemetry.detach(id) end)
    id
  end

  defp drain_evicted(acc) do
    receive do
      {:evicted, kind, entries, bytes} -> drain_evicted([{kind, entries, bytes} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # --- criteria 6, 6a, 7 ----------------------------------------------------

  @flood_limits [
    byte_budget: 8_388_608,
    max_payload_bytes: 65_536,
    max_topics: 5_000,
    max_topic_bytes: 64,
    history_per_topic: 50
  ]

  defp flood_topic(i), do: "flood/topic/" <> String.pad_leading(Integer.to_string(i), 6, "0")

  describe "criteria 6, 6a and 7: byte budget flood" do
    test "the store stays in the budget, evicts history first, then the oldest payloads" do
      budget = @flood_limits[:byte_budget]
      pid = start_store(@flood_limits)
      payload = :crypto.strong_rand_bytes(131_072)
      attach(&__MODULE__.send_evicted/4, self())

      gc([self(), pid])
      b0 = :erlang.memory(:binary)

      first_topics = Enum.map(1..10, &flood_topic/1)

      plan =
        for(t <- first_topics, _ <- 1..10, do: t) ++ Enum.map(11..5_000, &flood_topic/1)

      {events, _first_payload_seen} =
        Enum.reduce(plan, {[], false}, fn topic, {events, seen} ->
          assert byte_size(topic) <= 64
          assert {:ok, seq} = put(topic, payload)

          stats = Store.stats()
          assert stats.bytes <= budget, "bytes #{stats.bytes} > budget after put on #{topic}"

          # The entry just written is never evicted.
          last = Store.last(topic)
          assert last.seq == seq
          assert last.evicted == false
          assert byte_size(last.payload) == 65_536
          assert last.truncated == true
          assert last.size == 131_072

          new_events = drain_evicted([])
          payload_now = Enum.any?(new_events, fn {kind, _, _} -> kind == :payload end)

          if payload_now and not seen do
            # When the put with the first :payload event returns, all history of the
            # first 10 topics is gone (only the last message stays).
            for t <- first_topics do
              assert length(Store.history(t)) == 1, "history of #{t} not evicted first"
            end
          end

          {events ++ new_events, seen or payload_now}
        end)

      # Criterion 6: event order. No :history event after the first :payload event.
      kinds = Enum.map(events, fn {kind, _, _} -> kind end)
      assert :payload in kinds
      assert :history in kinds
      after_first_payload = Enum.drop_while(kinds, &(&1 != :payload))
      refute :history in after_first_payload

      for {kind, entries, bytes} <- events do
        assert kind in [:history, :payload]
        assert is_integer(entries) and entries > 0
        assert is_integer(bytes) and bytes > 0
      end

      # Criterion 6: the counted total and the entry shapes.
      stats = Store.stats()
      assert stats.topics == 5_000
      assert stats.bytes <= budget
      assert stats.bytes == counted_total()

      topics = Store.topics()
      assert length(topics) == 5_000

      for t <- topics, e <- Store.history(t) do
        if e.evicted do
          assert e.payload == nil
        else
          assert is_binary(e.payload)
        end

        if e.payload == nil, do: assert(e.evicted == true)
      end

      # Criterion 6a: least recently updated first.
      {evicted, kept} =
        topics
        |> Enum.map(&Store.last/1)
        |> Enum.split_with(& &1.evicted)

      assert evicted != []
      assert kept != []
      max_evicted = evicted |> Enum.map(& &1.seq) |> Enum.max()
      min_kept = kept |> Enum.map(& &1.seq) |> Enum.min()
      assert max_evicted < min_kept

      # Criterion 7: binary memory after garbage collection.
      gc([self(), pid])
      b1 = :erlang.memory(:binary)
      assert b1 - b0 <= budget + 4 * 1_024 * 1_024, "binary memory grew by #{b1 - b0}"
    end
  end

  # --- criterion 7a ---------------------------------------------------------

  describe "criterion 7a: small-message flood (heap binaries)" do
    test "200 000 puts stay in the budget and the ETS memory is at most the counted total" do
      budget = 16_777_216

      pid =
        start_store(
          history_per_topic: 1_000,
          byte_budget: budget,
          max_topics: 2_000,
          max_topic_bytes: 16,
          max_payload_bytes: 1_024
        )

      topics = for i <- 1..2_000, do: "t" <> String.pad_leading(Integer.to_string(i), 7, "0")
      assert Enum.all?(topics, &(byte_size(&1) == 8))
      topics = List.to_tuple(topics)

      for i <- 0..199_999 do
        topic = elem(topics, rem(i, 2_000))
        assert {:ok, _} = put(topic, <<rem(i, 256)>>)
        bytes = Store.stats().bytes
        assert bytes <= budget, "bytes #{bytes} > budget after put #{i}"
      end

      stats = Store.stats()
      assert stats.topics == 2_000
      assert stats.bytes == counted_total()

      ets = store_ets_bytes(pid)
      assert ets > 0
      assert ets <= stats.bytes, "ETS bytes #{ets} > counted #{stats.bytes}"
    end
  end

  # --- criterion 7b ---------------------------------------------------------

  describe "criterion 7b: store floor" do
    test "a flood at the exact floor ends in the budget and each put returns {:ok, seq}" do
      budget = 3_591_808

      start_store(
        max_topics: 1_000,
        max_topic_bytes: 1_024,
        max_payload_bytes: 262_144,
        history_per_topic: 50,
        byte_budget: budget
      )

      payload = :crypto.strong_rand_bytes(262_144)

      for i <- 1..1_000 do
        topic = String.pad_leading(Integer.to_string(i), 1_024, "f")
        assert byte_size(topic) == 1_024
        assert {:ok, seq} = put(topic, payload)
        assert is_integer(seq)
        assert Store.stats().bytes <= budget
      end

      stats = Store.stats()
      assert stats.topics == 1_000
      assert stats.bytes <= budget
      assert stats.bytes == counted_total()
    end
  end

  # --- criterion 7c ---------------------------------------------------------

  describe "criterion 7c: refc overhead" do
    test "ETS memory plus binary growth is at most the counted total" do
      pid =
        start_store(
          max_topics: 1_000,
          max_topic_bytes: 128,
          max_payload_bytes: 262_144,
          history_per_topic: 50,
          byte_budget: 67_108_864
        )

      gc([self(), pid])
      b0 = :erlang.memory(:binary)

      put_refc_flood()

      gc([self(), pid])
      b1 = :erlang.memory(:binary)

      stats = Store.stats()
      assert stats.topics == 1_000
      assert stats.entries == 50_000
      # 1 000 x (640 + 100) + 50 000 x (640 + 200), no eviction
      assert stats.bytes == 42_740_000

      ets = store_ets_bytes(pid)
      real = ets + (b1 - b0)

      assert real <= stats.bytes,
             "ETS #{ets} + binary growth #{b1 - b0} = #{real} > counted #{stats.bytes}"
    end
  end

  # The topics and payloads are made here, so the test process keeps no reference.
  defp put_refc_flood do
    for round <- 1..50, i <- 1..1_000 do
      topic = String.pad_trailing("refc/#{i}/", 100, "t")
      payload = String.pad_trailing("payload/#{round}/#{i}/", 100, "p")
      100 = byte_size(topic)
      100 = byte_size(payload)
      {:ok, _} = put(topic, payload)
    end

    :ok
  end

  # --- criterion 7e ---------------------------------------------------------

  @cost_limits [max_topic_bytes: 16, max_payload_bytes: 1_024, history_per_topic: 50]

  defp cost_run(max_topics, budget, counter) do
    pid = start_store([{:max_topics, max_topics}, {:byte_budget, budget} | @cost_limits])
    payload = :crypto.strong_rand_bytes(1_024)
    topics = for i <- 1..max_topics, do: "e/" <> String.pad_leading(Integer.to_string(i), 6, "0")
    assert Enum.all?(topics, &(byte_size(&1) <= 16))

    for t <- topics, do: assert({:ok, _} = put(t, payload))

    # The store is at the budget now.
    assert Store.stats().bytes > budget - 2 * (@overhead + 16 + 1_024)

    topic_tuple = List.to_tuple(topics)
    evicted_before = :counters.get(counter, 1)
    {:reductions, r0} = Process.info(pid, :reductions)

    results =
      for i <- 0..9_999 do
        put(elem(topic_tuple, rem(i, max_topics)), payload)
      end

    {:reductions, r1} = Process.info(pid, :reductions)
    evicted = :counters.get(counter, 1) - evicted_before

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert Store.stats().bytes <= budget
    :ok = stop_supervised(Store)

    {r1 - r0, evicted}
  end

  describe "criterion 7e: eviction cost bound" do
    test "the reductions with 50 000 topics are at most 2 x those with 1 000 topics" do
      counter = :counters.new(1, [])
      attach(&__MODULE__.count_evicted/4, counter)

      {red_a, evicted_a} = cost_run(50_000, 67_108_864, counter)
      {red_b, evicted_b} = cost_run(1_000, 2_097_152, counter)

      assert evicted_a <= 20_000, "store A evicted #{evicted_a} entries"
      assert evicted_b <= 20_000, "store B evicted #{evicted_b} entries"
      assert red_a <= 2 * red_b, "reductions A #{red_a} > 2 x B #{red_b}"
    end
  end

  # --- criterion 8 ----------------------------------------------------------

  describe "criterion 8: atom count" do
    test "a flood of 10 000 unique topics does not create atoms" do
      start_store([])

      # Warm up: load all code paths once.
      assert {:ok, _} = put("warm/up", ~s({"warm": 1}))
      Store.last("warm/up")
      Store.history("warm/up")
      Store.topics()
      Store.stats()

      before = :erlang.system_info(:atom_count)

      for i <- 1..10_000 do
        key = "key_" <> Base.encode16(:crypto.strong_rand_bytes(6))
        topic = "atoms/#{key}/#{i}"

        payload =
          case rem(i, 3) do
            0 -> ~s({"#{key}": #{i}, "nested": {"#{key}_inner": true}})
            1 -> :crypto.strong_rand_bytes(64)
            _ -> "#{key}=#{i}"
          end

        assert {:ok, _} = put(topic, payload)
        Store.last(topic)
      end

      Store.topics()
      Store.stats()

      assert :erlang.system_info(:atom_count) == before
    end
  end
end
