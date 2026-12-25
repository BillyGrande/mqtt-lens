defmodule MqttLens.StoreConcurrentReadTest do
  @moduledoc """
  Tests of `MqttLens.Store` for a read at the same time as a write (ml-226, criteria 1, 2, 3
  and 7).

  Specs: architecture/supervision-tree.md ("Store": `history/1` gives at most
  `history_per_topic` entries), architecture/resource-safety.md ("Byte budget rules",
  "Eviction index"; `history_per_topic` is 1 to 1 000).

  ## How the tests stop the Store between its table writes

  A race with many tries shows such a fault only by luck. Here the test decides the order. It
  compiles `lib/mqtt_lens/store.ex` one more time with two changes: the name of the module, and
  `EtsGate` in place of `:ets`. `EtsGate` calls the same `:ets` function, but a process that
  the test controls stops before each call and waits for the test. Thus each `:ets` call is one
  step, and the code under test is the code of the Store.

  One run has a writer (2 or more puts) and a reader (one `last/1` or `history/1`):

      j steps of the Store | k steps of the reader | i steps of the Store | rest of the reader

  The tests do the run for each j, k and i. A read between two table writes is k = 0, i = 0. A
  write between two steps of the reader is k > 0, i > 0.

  A reader that waits for the write to end is permitted: after 200 steps the test lets the
  writer end, then the reader must end.

  The tests of criteria 3 and 7 use the normal `MqttLens.Store`.

  The tests are not async: the Stores have registered names and named tables.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Store

  @stepped __MODULE__.SteppedStore
  @overhead 640
  @reader_steps 200
  @wait 5_000

  # The tests compile this module in setup_all.
  @compile {:no_warn_undefined, @stepped}

  defmodule EtsGate do
    @moduledoc false
    # The functions of :ets. A process in the gate stops before each call.

    @key {__MODULE__, :gate}

    # For the process that calls it: stop before each call and wait for `test_pid`.
    def close(test_pid), do: Process.put(@key, test_pid)
    def open, do: Process.delete(@key)

    for {fun, arity} <- :ets.module_info(:exports), fun != :module_info do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(fun)(unquote_splicing(args)) do
        stop(unquote(fun))
        apply(:ets, unquote(fun), unquote(args))
      end
    end

    defp stop(fun) do
      if test_pid = Process.get(@key) do
        ref = make_ref()
        send(test_pid, {:stopped, self(), ref, fun})

        receive do
          {^ref, :go} -> :ok
        end
      end
    end
  end

  # --- the stepped Store ------------------------------------------------------

  setup_all do
    path = Path.expand("../../lib/mqtt_lens/store.ex", __DIR__)

    {:defmodule, meta, [{:__aliases__, _, [:MqttLens, :Store]}, body]} =
      path |> File.read!() |> Code.string_to_quoted!(file: path)

    body =
      Macro.prewalk(body, fn
        :ets -> EtsGate
        node -> node
      end)

    [{@stepped, _}] = Code.compile_quoted({:defmodule, meta, [@stepped, body]}, path)

    on_exit(fn ->
      :code.delete(@stepped)
      :code.purge(@stepped)
    end)
  end

  defp start_stepped(opts) do
    start_supervised!({@stepped, opts})
  end

  # Runs `fun` in the Store process.
  defp in_store(store, fun) do
    :sys.replace_state(store, fn state ->
      fun.()
      state
    end)
  end

  defp message(topic, payload), do: %{topic: topic, payload: payload, retain: false, qos: 0}

  # --- one run ----------------------------------------------------------------

  # Gives {result, steps}. `steps` says which steps of the run took place, so the caller knows
  # when a larger j, k or i is the same run again.
  defp run(store, puts, read, {j, k, i}) do
    test_pid = self()
    in_store(store, fn -> EtsGate.close(test_pid) end)

    writer =
      spawn_link(fn ->
        for msg <- puts, do: {:ok, _} = @stepped.put(msg)
        send(test_pid, {:done, self(), nil})
      end)

    at = wait_stop(store, writer)
    {at, j_done} = advance(at, store, writer, j)

    reader =
      spawn_link(fn ->
        EtsGate.close(test_pid)
        send(test_pid, {:done, self(), read.()})
      end)

    {reader_at, k_done} = reader |> wait_stop(reader) |> advance(reader, reader, k)
    {at, i_done} = advance(at, store, writer, i)

    {reader_at, _} = advance(reader_at, reader, reader, @reader_steps)
    {:done, _} = finish(at, store, writer)
    {:done, result} = finish(reader_at, reader, reader)
    in_store(store, &EtsGate.open/0)

    {result, %{j: j_done == j, k: k_done == k, i: i_done == i}}
  end

  # The process `pid` is at its next stop, or `owner` has ended.
  defp wait_stop(pid, owner) do
    receive do
      {:stopped, ^pid, ref, _fun} -> {:at, ref}
      {:done, ^owner, result} -> {:done, result}
    after
      @wait -> flunk("no step and no end in #{@wait} ms")
    end
  end

  defp advance(at, pid, owner, steps, done \\ 0)
  defp advance({:done, _} = at, _pid, _owner, _steps, done), do: {at, done}
  defp advance(at, _pid, _owner, 0, done), do: {at, done}

  defp advance({:at, ref}, pid, owner, steps, done) do
    send(pid, {ref, :go})
    pid |> wait_stop(owner) |> advance(pid, owner, steps - 1, done + 1)
  end

  # A reader that needs more steps than this does not end.
  defp finish(at, pid, owner) do
    case advance(at, pid, owner, 10_000) do
      {{:done, _} = done, _} -> done
      _ -> flunk("a process did not end after 10 000 steps")
    end
  end

  # Does the run for each j, k and i. Gives a list of {{j, k, i}, result, check data}.
  defp all_runs(store, make_puts, read, before) do
    0
    |> Stream.iterate(&(&1 + 1))
    |> Enum.reduce_while([], fn j, acc ->
      case runs_k(store, make_puts, read, before, j, 0, []) do
        {:more, runs} -> {:cont, runs ++ acc}
        {:end, runs} -> {:halt, Enum.reverse(runs ++ acc)}
      end
    end)
  end

  defp runs_k(store, make_puts, read, before, j, k, acc) do
    {steps, runs} = runs_i(store, make_puts, read, before, {j, k, 0}, [])
    acc = runs ++ acc

    cond do
      not steps.j -> {:end, acc}
      not steps.k or k >= 6 -> {:more, acc}
      true -> runs_k(store, make_puts, read, before, j, k + 1, acc)
    end
  end

  defp runs_i(store, make_puts, read, before, {j, k, i} = order, acc) do
    data = before.()
    {result, steps} = run(store, make_puts.(), read, order)
    acc = [{order, result, data} | acc]

    # With k = 0 the reader does all its steps after i, the same as a larger j.
    if k == 0 or not steps.i,
      do: {steps, acc},
      else: runs_i(store, make_puts, read, before, {j, k, i + 1}, acc)
  end

  # All orders for one Store and one topic. The topic is in the Store before each write.
  defp explore(store, puts, topic, read) do
    runs = all_runs(store, puts, read, fn -> @stepped.last(topic).seq end)
    # The gate did stop the Store: a put has more than one table step.
    assert length(runs) > 10
    runs
  end

  defp assert_last(store, puts, topic) do
    runs = explore(store, puts, topic, fn -> @stepped.last(topic) end)

    assert_none(runs, "last/1 is nil for a known topic", fn {_, entry, _} -> entry == nil end)

    assert_none(runs, "last/1 gives an entry older than the last complete write", fn
      {_, entry, seq} -> entry.topic != topic or entry.seq < seq
    end)
  end

  defp assert_history(store, limit, puts, topic) do
    runs = explore(store, puts, topic, fn -> @stepped.history(topic) end)

    assert_none(runs, "history/1 has more than #{limit} entries", fn {_, entries, _} ->
      length(entries) > limit
    end)

    assert_none(runs, "history/1 is not newest first", fn {_, entries, _} ->
      seqs = Enum.map(entries, & &1.seq)
      seqs != seqs |> Enum.uniq() |> Enum.sort(:desc) or Enum.any?(entries, &(&1.topic != topic))
    end)
  end

  defp assert_none(runs, text, bad?) do
    bad = Enum.filter(runs, bad?)
    orders = bad |> Enum.take(8) |> Enum.map(&elem(&1, 0))

    assert bad == [],
           "#{text} in #{length(bad)} of #{length(runs)} orders, " <>
             "for example {j, k, i} = #{inspect(orders)}"
  end

  defp fill(topics, count) do
    for n <- 1..count, topic <- topics do
      {:ok, _} = @stepped.put(message(topic, "value #{n}"))
    end
  end

  # --- criteria 1 and 2 ---------------------------------------------------------

  # Neighbour topics in the ordered table: a read must not give their entries.
  defp start_full(limit) do
    store = start_stepped(history_per_topic: limit)
    fill(["r/a", "r/b", "r/c"], limit + 1)
    {store, fn -> [message("r/b", "new 1"), message("r/b", "new 2")] end}
  end

  # Each put of a full payload evicts from the other topic.
  defp start_full_budget(limit) do
    store = start_stepped([history_per_topic: limit] ++ small_limits())
    fill(["b/a", "b/b"], limit + 1)

    full = String.duplicate("p", 1_024)
    puts = fn -> [message("b/a", full), message("b/b", full)] end
    for msg <- puts.(), do: {:ok, _} = @stepped.put(msg)
    assert @stepped.last("b/a").evicted
    {store, puts}
  end

  describe "criterion 1: history/1 at each step of a write" do
    for limit <- [1, 2, 3] do
      test "history_per_topic #{limit}: at most #{limit} entries, newest first" do
        {store, puts} = start_full(unquote(limit))
        assert_history(store, unquote(limit), puts, "r/b")
      end
    end

    for limit <- [1, 2], topic <- ["b/a", "b/b"] do
      test "history_per_topic #{limit}, full byte budget: at most #{limit} entries of #{topic}" do
        {store, puts} = start_full_budget(unquote(limit))
        assert_history(store, unquote(limit), puts, unquote(topic))
      end
    end
  end

  describe "criterion 2: last/1 at each step of a write" do
    for limit <- [1, 2, 3] do
      test "history_per_topic #{limit}: not nil" do
        {store, puts} = start_full(unquote(limit))
        assert_last(store, puts, "r/b")
      end
    end

    for limit <- [1, 2], topic <- ["b/a", "b/b"] do
      test "history_per_topic #{limit}, full byte budget: not nil for #{topic}" do
        {store, puts} = start_full_budget(unquote(limit))
        assert_last(store, puts, unquote(topic))
      end
    end

    test "a topic below the limit: not nil" do
      store = start_stepped(history_per_topic: 1_000)
      fill(["r/a"], 1)
      assert_last(store, fn -> [message("r/a", "new")] end, "r/a")
    end
  end

  # The byte budget is the smallest that the Store accepts: one full payload fits.
  defp small_limits(max_topics \\ 2) do
    floor = max_topics * (2 * @overhead + 2 * 16) + @overhead + 16 + 1_024

    [max_topics: max_topics, max_topic_bytes: 16, max_payload_bytes: 1_024, byte_budget: floor]
  end

  # --- criterion 3 --------------------------------------------------------------

  # A simple model of the rules of a write: ring buffer, then history of the topic with the
  # oldest last message, then payload of the topic with the oldest last message (not the topic
  # of this write). `topics` is %{topic => [{seq, payload, evicted}]}, newest first.
  defp model_put(topics, limits, topic, payload, seq) do
    entries = [{seq, payload, false} | Map.get(topics, topic, [])]
    topics = Map.put(topics, topic, Enum.take(entries, limits[:history_per_topic]))
    model_evict(topics, limits[:byte_budget], topic, %{})
  end

  defp model_evict(topics, budget, current, evicted) do
    with true <- model_bytes(topics) > budget,
         {kind, topic} <- model_victim(topics, current) do
      {freed, entries} = model_drop(kind, topic, topics[topic])

      evicted =
        Map.update(evicted, kind, {1, freed}, fn {n, bytes} -> {n + 1, bytes + freed} end)

      model_evict(Map.put(topics, topic, entries), budget, current, evicted)
    else
      _ -> {topics, evicted}
    end
  end

  defp model_victim(topics, current) do
    history = for {topic, [{seq, _, _}, _ | _]} <- topics, do: {seq, topic}

    payload =
      for {topic, [{seq, p, _} | _]} <- topics, topic != current, p not in [nil, ""] do
        {seq, topic}
      end

    cond do
      history != [] -> {:history, history |> Enum.min() |> elem(1)}
      payload != [] -> {:payload, payload |> Enum.min() |> elem(1)}
      true -> nil
    end
  end

  defp model_drop(:history, topic, entries) do
    {{_, payload, _}, rest} = List.pop_at(entries, -1)
    {@overhead + byte_size(topic) + byte_size(payload || ""), rest}
  end

  defp model_drop(:payload, _topic, [{seq, payload, _} | rest]),
    do: {byte_size(payload), [{seq, nil, true} | rest]}

  defp model_bytes(topics) do
    Enum.sum_by(topics, fn {topic, entries} ->
      row = @overhead + byte_size(topic)
      row + Enum.sum_by(entries, fn {_, payload, _} -> row + byte_size(payload || "") end)
    end)
  end

  def handle_evicted(_event, %{entries: n, bytes: bytes}, %{kind: kind}, test_pid),
    do: send(test_pid, {:evicted, kind, {n, bytes}})

  defp evicted(acc \\ %{}) do
    receive do
      {:evicted, kind, value} -> evicted(Map.put(acc, kind, value))
    after
      0 -> acc
    end
  end

  describe "criterion 3: the state after each write" do
    setup do
      id = {__MODULE__, make_ref()}
      event = [:mqtt_lens, :store, :evicted]
      :ok = :telemetry.attach(id, event, &__MODULE__.handle_evicted/4, self())
      on_exit(fn -> :telemetry.detach(id) end)
    end

    for limit <- [1, 2, 3, 7] do
      test "history_per_topic #{limit}: entries, order, counts, bytes and eviction" do
        limits = [history_per_topic: unquote(limit)] ++ small_limits(6)
        start_supervised!({Store, limits})
        rand = :rand.seed_s(:exsss, {226, unquote(limit), 1})

        Enum.reduce(1..600, {%{}, %{}, rand}, fn n, {topics, counts, rand} ->
          {t, rand} = :rand.uniform_s(6, rand)
          {size, rand} = :rand.uniform_s(1_025, rand)
          {small, rand} = :rand.uniform_s(3, rand)
          topic = String.duplicate("t", t) <> "/#{t}"
          size = if small == 1, do: size - 1, else: rem(size, 20)
          payload = String.duplicate(<<rem(n, 256)>>, size)

          {:ok, seq} = Store.put(message(topic, payload))
          {topics, expected_evicted} = model_put(topics, limits, topic, payload, seq)
          counts = Map.update(counts, topic, 1, &(&1 + 1))

          assert evicted() == expected_evicted
          assert_same(topics, counts, limits)
          {topics, counts, rand}
        end)
      end
    end
  end

  defp assert_same(topics, counts, limits) do
    assert Store.topics() == topics |> Map.keys() |> Enum.sort()

    for {topic, entries} <- topics do
      history = Store.history(topic)
      assert Enum.map(history, &{&1.seq, &1.payload, &1.evicted}) == entries
      assert Store.last(topic) == hd(history)
      assert Store.count(topic) == counts[topic]
    end

    assert Store.stats() == %{
             topics: map_size(topics),
             entries: topics |> Map.values() |> Enum.sum_by(&length/1),
             bytes: model_bytes(topics),
             byte_budget: limits[:byte_budget]
           }
  end

  # --- criterion 7 --------------------------------------------------------------

  defp reductions_per_put(limit) do
    pid = start_supervised!({Store, history_per_topic: limit})
    for _ <- 1..limit, do: {:ok, _} = Store.put(message("cost/a", "x"))

    {:reductions, r0} = Process.info(pid, :reductions)
    for _ <- 1..2_000, do: {:ok, _} = Store.put(message("cost/a", "x"))
    {:reductions, r1} = Process.info(pid, :reductions)

    assert length(Store.history("cost/a")) == limit
    :ok = stop_supervised(Store)
    (r1 - r0) / 2_000
  end

  describe "criterion 7: the cost of a write" do
    test "a write to a full history of 1 000 costs at most 2 x a write to a history of 1" do
      small = reductions_per_put(1)
      large = reductions_per_put(1_000)
      assert large <= 2 * small, "reductions for one put: #{large} > 2 x #{small}"
    end
  end
end
