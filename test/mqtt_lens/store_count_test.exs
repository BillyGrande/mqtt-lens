defmodule MqttLens.StoreCountTest do
  @moduledoc """
  Tests of `MqttLens.Store.count/1` (ml-dek.5, criteria 1 to 3).

  Specs: architecture/supervision-tree.md ("Store"), architecture/resource-safety.md
  ("Byte budget rules").

  Contract under test:

    * `Store.count(topic)` is the number of `put/1` calls that stored a message for exactly
      this topic since the Store started. `history_per_topic` and eviction do not make it
      smaller. A `put/1` that returns `{:dropped, _}` does not count.
    * It returns `0` for an unknown topic, for a non-binary argument and when the tables do
      not exist. It never raises. It reads ETS in the caller process.
    * It does not change the counted bytes of `Store.stats/0`.

  The tests are not async: the Store has a registered name and named tables.
  """
  use ExUnit.Case, async: false

  import MqttLensWeb.StoreFixtures

  alias MqttLens.Store

  @not_binary [nil, :atom, 123, 1.5, ~c"c/a", ["c/a"], {"c/a"}, %{topic: "c/a"}, <<5::3>>]

  defp put_times(topic, times, payload \\ "x") do
    for _ <- 1..times, do: put_message!(topic, payload)
    :ok
  end

  # --- criterion 1 ----------------------------------------------------------

  describe "count/1 is the number of stored messages (criterion 1)" do
    test "each put adds 1, also above history_per_topic" do
      start_test_store(history_per_topic: 5)

      for n <- 1..12 do
        put_message!("c/a", "m#{n}")
        assert Store.count("c/a") == n
      end

      assert length(Store.history("c/a")) == 5
    end

    test "the count is correct with history_per_topic 1" do
      start_test_store(history_per_topic: 1)
      put_times("c/a", 4)
      assert Store.count("c/a") == 4
      assert length(Store.history("c/a")) == 1
    end

    test "each topic has its own count, with no count of the topics below it" do
      start_test_store()

      for topic <- ["c", "c/a", "c/a/b", "c/a", "c/a/b", "c/a/b"], do: put_message!(topic, "x")

      assert Store.count("c") == 1
      assert Store.count("c/a") == 2
      assert Store.count("c/a/b") == 3
    end

    test "equal, empty, retained and cut payloads count" do
      start_test_store(small_store_opts())
      put_message!("c/a", "same")
      put_message!("c/a", "same")
      put_message!("c/a", "")
      put_message!("c/a", "kept", retain: true, qos: 1)
      assert put_message!("c/a", String.duplicate("b", 1_500)).truncated
      assert Store.count("c/a") == 5
    end

    test "eviction of history does not change the count" do
      start_test_store(small_store_opts())
      put_times("c/a", 3)
      assert length(Store.history("c/a")) == 3

      fill_until_evicted!("c/a", "fill")

      assert length(Store.history("c/a")) == 1, "self-check: the history is evicted"
      assert Store.count("c/a") == 3
    end

    test "the count grows after the payload is evicted" do
      start_test_store(small_store_opts())
      put_message!("c/a", "x")
      assert fill_until_evicted!("c/a", "fill").evicted
      assert Store.count("c/a") == 1

      put_message!("c/a", "y")
      assert Store.count("c/a") == 2
    end

    test "all counts are correct while the Store evicts on many puts" do
      start_test_store([history_per_topic: 3] ++ small_store_opts())
      payload = String.duplicate("p", 700)

      # Topic n gets a message in each round that n divides, so the counts are different.
      plan = for round <- 1..60, n <- 1..10, rem(round, n) == 0, do: "c/#{n}"

      expected =
        Enum.reduce(plan, %{}, fn topic, counts ->
          put_message!(topic, payload)
          counts = Map.update(counts, topic, 1, &(&1 + 1))
          assert Store.count(topic) == counts[topic]
          counts
        end)

      assert expected["c/1"] == 60 and expected["c/10"] == 6
      assert Map.new(Store.topics(), &{&1, Store.count(&1)}) == expected
      assert Enum.any?(Store.topics(), &Store.last(&1).evicted), "self-check: no eviction"
    end

    test "a dropped message does not count" do
      start_test_store(max_topics: 2)
      put_message!("c/a", "x")
      put_message!("c/b", "x")

      assert Store.put(%{topic: "c/new", payload: "x", retain: false, qos: 0}) ==
               {:dropped, :max_topics}

      assert Store.count("c/new") == 0
      put_message!("c/a", "y")
      assert Store.count("c/a") == 2
      assert Store.count("c/b") == 1
    end

    test "a restart of the Store sets the counts to 0" do
      start_test_store()
      put_times("c/a", 3)
      assert Store.count("c/a") == 3

      :ok = stop_supervised(Store)
      start_test_store()

      assert Store.count("c/a") == 0
      put_message!("c/a", "x")
      assert Store.count("c/a") == 1
    end
  end

  # --- criterion 2 ----------------------------------------------------------

  describe "count/1 returns 0 and does not raise (criterion 2)" do
    test "for an unknown topic" do
      start_test_store()
      put_message!("c/a", "x")

      for topic <- ["no/such/topic", "c", "c/", "c/a/b", "c/#", "c/+", "#", "", <<255>>] do
        assert Store.count(topic) == 0, "topic #{inspect(topic)}"
      end
    end

    test "for an argument that is not a binary" do
      start_test_store()
      put_message!("c/a", "x")
      for bad <- @not_binary, do: assert(Store.count(bad) == 0, "argument #{inspect(bad)}")
    end

    test "when the Store did not start" do
      assert Process.whereis(Store) == nil
      for topic <- ["c/a" | @not_binary], do: assert(Store.count(topic) == 0)
    end

    test "after the Store stops" do
      start_test_store()
      put_message!("c/a", "x")
      :ok = stop_supervised(Store)
      for topic <- ["c/a" | @not_binary], do: assert(Store.count(topic) == 0)
    end

    test "count/1 does not call the Store process" do
      start_test_store()
      put_times("c/a", 2)
      pid = Process.whereis(Store)
      :ok = :sys.suspend(pid)

      try do
        task = Task.async(fn -> Store.count("c/a") end)
        assert {:ok, 2} = Task.yield(task, 2_000) || Task.shutdown(task)
      after
        :sys.resume(pid)
      end
    end
  end

  # --- criterion 3 ----------------------------------------------------------

  describe "the byte budget (criterion 3)" do
    test "a larger count does not change the counted bytes" do
      start_test_store(history_per_topic: 2)
      put_times("c/a", 2)
      row = Store.overhead_bytes() + byte_size("c/a")
      # One topic row and two entries with a payload of 1 byte.
      expected = row + 2 * (row + 1)
      assert Store.stats().bytes == expected

      put_times("c/a", 1_000)

      assert Store.count("c/a") == 1_002
      assert Store.stats().bytes == expected
      assert Store.stats().entries == 2
    end
  end
end
