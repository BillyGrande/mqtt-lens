defmodule MqttLens.DispatcherTest do
  @moduledoc """
  Tests of `MqttLens.Dispatcher` (ml-mna.4, criteria 1-7b).

  Specs: architecture/supervision-tree.md ("Dispatcher", "Crash reports
  (T17)", "Start order"), architecture/resource-safety.md ("Store limits
  (T6)", "Process limits (T6, T8)").

  Contract under test:

    * `Dispatcher.start_link/1` takes the options `:batch_max`,
      `:batch_interval_ms`, `:pubsub` and `:name`. The tests start the
      Dispatcher with `start_supervised/1`, the name `MqttLens.Dispatcher`
      (so `push/2` finds it) and their own `Phoenix.PubSub`.
    * `push(topic, seq)` is a cast to the process with the name
      `MqttLens.Dispatcher`.
    * The broadcasts go to the PubSub topic `"mqtt_lens:messages"`. The tests
      subscribe with `Phoenix.PubSub.subscribe/2` on their own PubSub.
    * Criterion 7b makes the Dispatcher crash with a call that no normal
      `handle_call` clause matches. The Dispatcher can either have no clause
      for it, or a catch-all clause that stops with a fixed atom reason
      (the design of the Store, ml-mna.3). The test accepts both.

  The tests are not async: the Dispatcher has a registered name.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MqttLens.Dispatcher

  @name MqttLens.Dispatcher
  @pubsub MqttLens.DispatcherTest.PubSub
  @topic "mqtt_lens:messages"
  @telemetry_event [:mqtt_lens, :dispatcher, :resync]

  # --- helpers --------------------------------------------------------------

  defp start_pubsub do
    start_supervised!({Phoenix.PubSub, name: @pubsub})
  end

  defp start_dispatcher(opts) do
    opts =
      opts
      |> Keyword.put_new(:name, @name)
      |> Keyword.put_new(:pubsub, @pubsub)

    start_supervised!({Dispatcher, opts})
  end

  defp subscribe, do: :ok = Phoenix.PubSub.subscribe(@pubsub, @topic)

  def handle_telemetry(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry, event, measurements, metadata})
  end

  defp attach_telemetry do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @telemetry_event, &__MODULE__.handle_telemetry/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp flush_mailbox do
    receive do
      _ -> flush_mailbox()
    after
      0 -> :ok
    end
  end

  defp queue_len(pid \\ self()) do
    {:message_queue_len, n} = Process.info(pid, :message_queue_len)
    n
  end

  # All binaries in a term (maps, structs, lists, tuples).
  defp binaries_in(term) when is_binary(term), do: [term]
  defp binaries_in(term) when is_map(term), do: binaries_in(Map.to_list(term))
  defp binaries_in(term) when is_tuple(term), do: binaries_in(Tuple.to_list(term))

  defp binaries_in([h | t]), do: binaries_in(h) ++ binaries_in(t)
  defp binaries_in(_other), do: []

  # --- criterion 1 and 4: one batch, oldest first, no payload ----------------

  describe "criterion 1 and 4: batch" do
    test "3 pushes give exactly one batch within 2 x batch_interval_ms, oldest first" do
      interval = 100
      start_pubsub()
      start_dispatcher(batch_max: 500, batch_interval_ms: interval)
      subscribe()

      Dispatcher.push("c1/a", 1)
      Dispatcher.push("c1/b", 2)
      Dispatcher.push("c1/c", 3)

      assert_receive {:mqtt_lens, :batch, items}, 2 * interval
      assert items == [{"c1/a", 1}, {"c1/b", 2}, {"c1/c", 3}]

      refute_receive {:mqtt_lens, :batch, _}, 3 * interval
      refute_received {:mqtt_lens, :resync}
    end

    test "each batch item is a {binary, positive integer} tuple, with no payload" do
      interval = 100
      start_pubsub()
      start_dispatcher(batch_max: 500, batch_interval_ms: interval)
      subscribe()

      for i <- 1..20, do: Dispatcher.push("c4/topic/#{i}", i)

      assert_receive {:mqtt_lens, :batch, items}, 2 * interval
      assert items != []

      for item <- items do
        assert is_tuple(item) and tuple_size(item) == 2, "item #{inspect(item)} is not a 2-tuple"
        {t, seq} = item
        assert is_binary(t)
        assert is_integer(seq) and seq > 0
      end
    end
  end

  # --- criterion 2: no push, no broadcast -----------------------------------

  describe "criterion 2: no push" do
    test "no push in an interval gives no broadcast" do
      interval = 50
      start_pubsub()
      start_dispatcher(batch_max: 500, batch_interval_ms: interval)
      subscribe()

      refute_receive {:mqtt_lens, :batch, _}, 5 * interval
      refute_received {:mqtt_lens, :resync}
    end
  end

  # --- criterion 3: overflow gives resync -----------------------------------

  describe "criterion 3: overflow" do
    test "11 pushes with batch_max 10 give one resync, no batch, one telemetry event, next interval empty" do
      interval = 300
      start_pubsub()
      start_dispatcher(batch_max: 10, batch_interval_ms: interval)
      subscribe()
      attach_telemetry()

      for i <- 1..11, do: Dispatcher.push("c3/topic/#{i}", i)

      assert_receive {:mqtt_lens, :resync}, 2 * interval
      assert_receive {:telemetry, @telemetry_event, _measurements, _metadata}, interval

      # Two more intervals: no batch with old items, no second resync.
      refute_receive {:mqtt_lens, :batch, _}, 2 * interval
      refute_received {:mqtt_lens, :resync}
      refute_received {:telemetry, @telemetry_event, _, _}

      # The next interval starts empty: one push gives a batch with only it.
      Dispatcher.push("c3/after", 12)
      assert_receive {:mqtt_lens, :batch, items}, 2 * interval
      assert items == [{"c3/after", 12}]
      refute_received {:telemetry, @telemetry_event, _, _}
    end
  end

  # --- criterion 4a: topic copy (T6) ----------------------------------------

  describe "criterion 4a: topic copy" do
    test "a sub-binary topic of a 10 MiB binary is copied in the state and in the batch" do
      interval = 1_000
      start_pubsub()
      start_dispatcher(batch_max: 500, batch_interval_ms: interval)
      subscribe()

      # Above 64 bytes, so the slice is a sub-binary (OTP 27+ copies a
      # slice of 64 bytes or less at once).
      big = :binary.copy("x", 10 * 1024 * 1024)
      topic = binary_part(big, 1_000, 200)
      assert byte_size(topic) == 200
      assert :binary.referenced_byte_size(topic) > byte_size(topic)

      Dispatcher.push(topic, 1)

      state = :sys.get_state(@name)
      in_state = state |> binaries_in() |> Enum.filter(&(&1 == topic))
      assert in_state != [], "the topic is not in the Dispatcher state before the broadcast"

      for t <- in_state do
        assert :binary.referenced_byte_size(t) == byte_size(t),
               "the state holds a sub-binary of #{:binary.referenced_byte_size(t)} bytes"
      end

      assert_receive {:mqtt_lens, :batch, [{t, 1}]}, 2 * interval
      assert t == topic
      assert :binary.referenced_byte_size(t) == byte_size(t)
    end
  end

  # --- criterion 5: overloaded?/0 -------------------------------------------

  describe "criterion 5: overloaded?/0" do
    test "false with 50 messages in the caller mailbox, true with 51" do
      flush_mailbox()
      assert queue_len() == 0

      for i <- 1..50, do: send(self(), {:filler, i})
      assert queue_len() == 50
      assert Dispatcher.overloaded?() == false

      send(self(), {:filler, 51})
      assert queue_len() == 51
      assert Dispatcher.overloaded?() == true

      flush_mailbox()
    end
  end

  # --- criterion 6: drain/0 -------------------------------------------------

  describe "criterion 6: drain/0" do
    test "removes batch and resync messages, keeps the other messages, returns the count" do
      flush_mailbox()

      send(self(), {:other, 1})
      send(self(), {:mqtt_lens, :batch, [{"c6/a", 1}]})
      send(self(), {:mqtt_lens, :resync})
      send(self(), {:mqtt_lens, :other})
      send(self(), {:mqtt_lens, :batch, []})
      send(self(), {:mqtt_lens, :batch, [{"c6/b", 2}, {"c6/c", 3}]})
      send(self(), {:other, 2})
      send(self(), {:mqtt_lens, :resync})

      assert Dispatcher.drain() == 5

      {:messages, messages} = Process.info(self(), :messages)
      assert messages == [{:other, 1}, {:mqtt_lens, :other}, {:other, 2}]

      assert Dispatcher.drain() == 0
      flush_mailbox()
    end

    test "returns 0 with an empty mailbox" do
      flush_mailbox()
      assert Dispatcher.drain() == 0
    end
  end

  # --- criterion 7: slow client ---------------------------------------------

  describe "criterion 7: slow client" do
    @tag timeout: 120_000
    test "a subscriber that does not read for 200 intervals drains to empty; the state is bounded" do
      interval = 10
      batch_max = 500
      per_interval = 1_000
      rounds = 200

      start_pubsub()
      pid = start_dispatcher(batch_max: batch_max, batch_interval_ms: interval)

      test_pid = self()

      subscriber =
        spawn_link(fn ->
          :ok = Phoenix.PubSub.subscribe(@pubsub, @topic)
          send(test_pid, {:subscribed, self()})

          receive do
            {:drain, from} ->
              before = Process.info(self(), :message_queue_len)
              count = Dispatcher.drain()
              {:messages, left} = Process.info(self(), :messages)
              send(from, {:drained, before, count, left})
          end
        end)

      assert_receive {:subscribed, ^subscriber}, 1_000

      # Size of one batch item with a topic of the same shape as below.
      item_words = :erts_debug.size([{"slow/topic/99999", 99_999}])
      bound = batch_max * (item_words + 4) + 2_000

      sizes =
        for r <- 1..rounds do
          for i <- 1..per_interval do
            Dispatcher.push("slow/topic/#{i}", r * per_interval + i)
          end

          size = :erts_debug.size(:sys.get_state(pid))
          Process.sleep(interval)
          size
        end

      max_size = Enum.max(sizes)

      assert max_size < bound,
             "Dispatcher state size #{max_size} words is not below the bound #{bound} words"

      # The last broadcast is done after some more intervals.
      Process.sleep(5 * interval)

      send(subscriber, {:drain, self()})
      assert_receive {:drained, {:message_queue_len, before}, count, left}, 5_000

      assert before > 0, "the subscriber received no broadcast"
      assert count > 0

      refute Enum.any?(left, &match?({:mqtt_lens, :batch, _}, &1)),
             "batch messages are left after drain/0"

      refute Enum.any?(left, &match?({:mqtt_lens, :resync}, &1)),
             "resync messages are left after drain/0"

      assert left == []
    end
  end

  # --- criterion 7a: resync at start ----------------------------------------

  describe "criterion 7a: resync at start" do
    test "a subscriber that subscribed before the start receives exactly one resync" do
      interval = 50
      start_pubsub()
      subscribe()

      start_dispatcher(batch_max: 500, batch_interval_ms: interval)

      assert_receive {:mqtt_lens, :resync}, 1_000
      refute_receive {:mqtt_lens, :resync}, 5 * interval
      refute_received {:mqtt_lens, :batch, _}
    end
  end

  # --- spec note: off-heap message queue ------------------------------------

  describe "message queue data (spec, Start order)" do
    test "the Dispatcher process sets :message_queue_data to :off_heap" do
      start_pubsub()
      pid = start_dispatcher(batch_max: 500, batch_interval_ms: 100)

      assert Process.info(pid, :message_queue_data) == {:message_queue_data, :off_heap}
    end
  end

  # --- criterion 7b: crash report (T17) -------------------------------------

  @known_topics [
    "kt7b/alpha/SECRET-TOPIC-ONE",
    "kt7b/beta/SECRET-TOPIC-TWO",
    "kt7b/gamma/SECRET-TOPIC-THREE"
  ]
  @crash_topic "kt7b/crash/SECRET-TOPIC-CRASH"

  defp secrets, do: @known_topics ++ [@crash_topic]

  defp refute_secrets(text) do
    for s <- secrets() do
      refute String.contains?(text, s), "found #{inspect(s)} in:\n#{text}"
    end
  end

  defp push_known do
    @known_topics
    |> Enum.with_index(1)
    |> Enum.each(fn {t, seq} -> Dispatcher.push(t, seq) end)
  end

  describe "criterion 7b: crash report (T17)" do
    test ":sys.get_status/1 with items in the current batch shows no topic" do
      start_pubsub()
      pid = start_dispatcher(batch_max: 500, batch_interval_ms: 5_000)
      push_known()

      # The items are in the current batch (the interval is long).
      state = :sys.get_state(pid)
      in_state = binaries_in(state)
      assert Enum.any?(@known_topics, &(&1 in in_state)), "no item in the current batch"

      status = :sys.get_status(pid)
      refute_secrets(inspect(status, limit: :infinity, printable_limit: :infinity))
    end

    test "a crash log has the crash line and no topic" do
      start_pubsub()
      pid = start_dispatcher(batch_max: 500, batch_interval_ms: 5_000)
      push_known()
      # All casts are handled before the crash call.
      _ = :sys.get_state(pid)
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          assert {_, _} = catch_exit(GenServer.call(pid, {:no_such_call, @crash_topic}))
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
        end)

      assert log =~ "terminating"
      refute_secrets(log)
    end

    test "format_status/1 does not raise for a state that is not the Dispatcher struct" do
      for state <- [nil, :garbage, %{}, %{items: [{@crash_topic, 1}]}, {:state, @crash_topic}] do
        status = %{
          state: state,
          message: {:"$gen_cast", {:push, @crash_topic, 1}},
          reason: :normal,
          log: [],
          name: @name
        }

        result = Dispatcher.format_status(status)
        assert is_map(result)
        refute_secrets(inspect(result, limit: :infinity, printable_limit: :infinity))
      end
    end

    test "format_status/1 puts arities in place of arguments in the reason and empties the log" do
      args = [{:no_such_call, @crash_topic}, {self(), make_ref()}, %{}]

      reason =
        {%FunctionClauseError{
           module: Dispatcher,
           function: :handle_call,
           arity: 3,
           args: args
         },
         [
           {Dispatcher, :handle_call, args, [file: ~c"lib/mqtt_lens/dispatcher.ex", line: 1]},
           {:gen_server, :try_handle_call, 4, [file: ~c"gen_server.erl", line: 1]}
         ]}

      status = %{
        state: nil,
        message: {:no_such_call, @crash_topic},
        reason: reason,
        log: [{:in, {:"$gen_cast", {:push, @crash_topic, 1}}}],
        name: @name
      }

      result = Dispatcher.format_status(status)
      assert is_map(result)
      assert Map.get(result, :log, []) == []
      refute_secrets(inspect(result, limit: :infinity, printable_limit: :infinity))
    end
  end
end
