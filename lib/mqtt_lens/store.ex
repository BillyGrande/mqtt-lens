defmodule MqttLens.Store do
  @moduledoc """
  ETS topic store: last value, history ring buffer, payload cut and the two-step byte budget.

  The process is the only writer. Reads run in the caller process and read ETS directly, so
  they never call the GenServer and never raise when the tables are missing.

  Tables (all `:protected`, named, `read_concurrency: true`):

    * entries: `:ordered_set`, `{{topic, seq}, %Entry{}}`
    * topics: `:ordered_set`, `{topic, last_seq, entry_count, total_count}`. `total_count`
      is the number of stored messages since the Store started; ring buffer and eviction
      do not change it, and it is not part of the byte budget.
    * history index: `:ordered_set`, `{{last_seq, topic}}`, topics with history other than
      the last message
    * payload index: `:ordered_set`, `{{last_seq, topic}}`, topics whose last message has a
      payload
    * meta: `{:stats, topics, entries, bytes, byte_budget}` and `{:version, start, topics}`

  Eviction takes the first key of an index, so each evicted item costs O(log n) and `put/1`
  never scans all topics (architecture/resource-safety.md, "Eviction index").
  """

  use GenServer

  alias MqttLens.Store.Entry

  @overhead_bytes 640
  @call_timeout 1_000

  @defaults [
    byte_budget: 268_435_456,
    max_payload_bytes: 262_144,
    max_topics: 50_000,
    max_topic_bytes: 1_024,
    history_per_topic: 50
  ]

  @entries __MODULE__.Entries
  @topics __MODULE__.Topics
  @hist_idx __MODULE__.HistoryIndex
  @pay_idx __MODULE__.PayloadIndex
  @meta __MODULE__.Meta

  @table_opts [:protected, :named_table, {:read_concurrency, true}]

  defstruct [
    :byte_budget,
    :max_payload_bytes,
    :max_topics,
    :max_topic_bytes,
    :history_per_topic,
    :start,
    topics: 0,
    entries: 0,
    bytes: 0
  ]

  # --- public API -----------------------------------------------------------

  @doc "The fixed overhead in bytes of one ETS row, used in the byte budget."
  @spec overhead_bytes() :: pos_integer()
  def overhead_bytes, do: @overhead_bytes

  @doc "Starts the store. Options: the `[limits]` keys with spec defaults, and `:name`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Stores one message. Returns `{:ok, seq}` or `{:dropped, :max_topics}`."
  @spec put(%{topic: binary(), payload: binary(), retain: boolean(), qos: 0..2}) ::
          {:ok, pos_integer()} | {:dropped, :max_topics}
  def put(%{topic: topic, payload: payload, retain: retain, qos: qos})
      when is_binary(topic) and is_binary(payload) do
    msg = %{topic: topic, payload: payload, retain: retain, qos: qos}
    GenServer.call(__MODULE__, {:put, msg}, @call_timeout)
  end

  @doc "All topic names, sorted."
  @spec topics() :: [binary()]
  def topics do
    :ets.select(@topics, [{{:"$1", :_, :_, :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  @doc """
  A value that changes when the list of `topics/0` changes: the id of this Store start and
  the number of topics. A topic is never removed. It is `nil` with no Store.
  """
  @spec topics_version() :: {reference(), non_neg_integer()} | nil
  def topics_version do
    case :ets.lookup(@meta, :version) do
      [{:version, start, topics}] -> {start, topics}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "The newest entry of a topic, or `nil`."
  @spec last(term()) :: Entry.t() | nil
  def last(topic) when is_binary(topic) do
    case :ets.prev(@entries, {topic, :infinity}) do
      {^topic, _seq} = key -> lookup_entry(key)
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def last(_topic), do: nil

  @doc "The entries of a topic, newest first."
  @spec history(term()) :: [Entry.t()]
  def history(topic) when is_binary(topic) do
    :ets.select_reverse(@entries, [{{{topic, :_}, :"$1"}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  def history(_topic), do: []

  @doc """
  The number of stored messages of a topic since the Store started. It is 0 for an unknown
  topic, for a term that is not a binary and when the table is missing.
  """
  @spec count(term()) :: non_neg_integer()
  def count(topic) when is_binary(topic) do
    :ets.lookup_element(@topics, topic, 4, 0)
  rescue
    ArgumentError -> 0
  end

  def count(_topic), do: 0

  @doc "Counters of the store."
  @spec stats() :: %{
          topics: non_neg_integer(),
          entries: non_neg_integer(),
          bytes: non_neg_integer(),
          byte_budget: pos_integer()
        }
  def stats do
    case :ets.lookup(@meta, :stats) do
      [{:stats, topics, entries, bytes, budget}] ->
        %{topics: topics, entries: entries, bytes: bytes, byte_budget: budget}

      _ ->
        empty_stats()
    end
  rescue
    ArgumentError -> empty_stats()
  end

  defp empty_stats do
    budget =
      case Application.get_env(:mqtt_lens, :limits) do
        %{byte_budget: b} when is_integer(b) -> b
        _ -> @defaults[:byte_budget]
      end

    %{topics: 0, entries: 0, bytes: 0, byte_budget: budget}
  end

  defp lookup_entry(key) do
    case :ets.lookup(@entries, key) do
      [{^key, entry}] -> entry
      [] -> nil
    end
  end

  # --- GenServer ------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:message_queue_data, :off_heap)
    limits = Keyword.merge(@defaults, Keyword.take(opts, Keyword.keys(@defaults)))
    state = struct!(__MODULE__, [start: make_ref()] ++ limits)

    case floor_check(state) do
      :ok ->
        create_tables()
        write_stats(state)
        {:ok, state}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp floor_check(state) do
    floor =
      state.max_topics * (2 * @overhead_bytes + 2 * state.max_topic_bytes) +
        (@overhead_bytes + state.max_topic_bytes + state.max_payload_bytes)

    if state.byte_budget >= floor,
      do: :ok,
      else: {:error, {:store_floor, floor, state.byte_budget}}
  end

  defp create_tables do
    for {name, type} <- [
          {@entries, :ordered_set},
          {@topics, :ordered_set},
          {@hist_idx, :ordered_set},
          {@pay_idx, :ordered_set},
          {@meta, :set}
        ] do
      :ets.new(name, [type | @table_opts])
    end

    :ok
  end

  @impl true
  def handle_call({:put, msg}, _from, state) do
    {reply, state} = do_put(msg, state)
    write_stats(state)
    {:reply, reply, state}
  end

  # An unknown call stops the Store with an atom reason. A FunctionClauseError would put the
  # call arguments (topics and payloads) in the stack trace of the crash report, and
  # format_status/1 cannot reach the stack trace (T17).
  def handle_call(_msg, _from, state), do: {:stop, :unexpected_call, state}

  @impl true
  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    status
    |> Map.update(:state, :redacted, &format_state/1)
    |> Map.update(:message, :redacted, &format_message/1)
    |> Map.update(:reason, :redacted, &format_reason/1)
    |> Map.put(:log, [])
  end

  defp format_state(%__MODULE__{} = s) do
    %{
      topics: s.topics,
      entries: s.entries,
      bytes: s.bytes,
      byte_budget: s.byte_budget,
      max_topics: s.max_topics
    }
  end

  defp format_state(_other), do: :redacted

  defp format_message({:put, %{topic: t, payload: p}}) when is_binary(t) and is_binary(p),
    do: {:put, %{topic_bytes: byte_size(t), payload_bytes: byte_size(p)}}

  defp format_message(_other), do: :redacted

  defp format_reason({reason, stack}) when is_list(stack) do
    {redact_reason(reason), Enum.map(stack, &redact_frame/1)}
  end

  defp format_reason(reason) when is_atom(reason), do: reason
  defp format_reason(_other), do: :redacted

  defp redact_reason(reason) when is_atom(reason), do: reason
  defp redact_reason(%{__exception__: true, __struct__: module}), do: module
  defp redact_reason(_other), do: :redacted

  defp redact_frame({m, f, args, loc}) when is_list(args), do: {m, f, length(args), loc}
  defp redact_frame(frame), do: frame

  # --- put ------------------------------------------------------------------

  defp do_put(msg, state) do
    topic_row = lookup_topic(msg.topic)

    if topic_row == nil and state.topics >= state.max_topics do
      :telemetry.execute([:mqtt_lens, :ingest, :dropped], %{count: 1}, %{reason: :max_topics})
      {{:dropped, :max_topics}, state}
    else
      {seq, state} = store_message(msg, topic_row, state)
      {{:ok, seq}, state}
    end
  end

  defp lookup_topic(topic) do
    case :ets.lookup(@topics, topic) do
      [row] -> row
      [] -> nil
    end
  end

  defp build_entry(msg, topic, state) do
    size = byte_size(msg.payload)

    %Entry{
      topic: topic,
      payload: cut_copy(msg.payload, state.max_payload_bytes),
      size: size,
      truncated: size > state.max_payload_bytes,
      evicted: false,
      retain: msg.retain,
      qos: msg.qos,
      seq: System.unique_integer([:positive, :monotonic]),
      received_at: System.system_time(:millisecond)
    }
  end

  defp store_message(msg, topic_row, state) do
    {topic, state} = topic_term(msg.topic, topic_row, state)
    entry = build_entry(msg, topic, state)
    seq = entry.seq

    {count, total} = drop_old_index_keys(topic_row)
    :ets.insert(@entries, {{topic, seq}, entry})
    cost = @overhead_bytes + byte_size(topic) + byte_size(entry.payload)
    state = %{state | entries: state.entries + 1, bytes: state.bytes + cost}

    {state, count} = ring_drop(state, topic, count + 1)
    :ets.insert(@topics, {topic, seq, count, total + 1})
    if count > 1, do: :ets.insert(@hist_idx, {{seq, topic}})

    {state, evicted} = evict(state, %{history: {0, 0}, payload: {0, 0}})
    if entry.payload != <<>>, do: :ets.insert(@pay_idx, {{seq, topic}})

    emit(evicted)
    :telemetry.execute([:mqtt_lens, :ingest, :stored], %{count: 1, bytes: cost}, %{})
    {seq, state}
  end

  defp topic_term(topic, nil, state) do
    topic = :binary.copy(topic)
    bytes = state.bytes + @overhead_bytes + byte_size(topic)
    {topic, %{state | topics: state.topics + 1, bytes: bytes}}
  end

  defp topic_term(_topic, {stored, _seq, _count, _total}, state), do: {stored, state}

  defp cut_copy(payload, max) when byte_size(payload) > max,
    do: :binary.copy(binary_part(payload, 0, max))

  defp cut_copy(payload, _max), do: :binary.copy(payload)

  # Returns the entry count and the total count of the old topic row.
  defp drop_old_index_keys(nil), do: {0, 0}

  defp drop_old_index_keys({topic, last_seq, count, total}) do
    :ets.delete(@hist_idx, {last_seq, topic})
    :ets.delete(@pay_idx, {last_seq, topic})
    {count, total}
  end

  # Ring buffer: drops the oldest entry when the topic has too many. Returns the new count.
  defp ring_drop(state, topic, count) when count > state.history_per_topic do
    {state, _freed} = drop_oldest(state, topic)
    {state, count - 1}
  end

  defp ring_drop(state, _topic, count), do: {state, count}

  # Drops the oldest entry of a topic. Returns the new state and the bytes that it freed.
  defp drop_oldest(state, topic) do
    {^topic, _seq} = key = :ets.next(@entries, {topic, 0})
    [{^key, entry}] = :ets.take(@entries, key)
    freed = @overhead_bytes + byte_size(topic) + payload_bytes(entry)
    {%{state | entries: state.entries - 1, bytes: state.bytes - freed}, freed}
  end

  defp payload_bytes(%Entry{payload: p}) when is_binary(p), do: byte_size(p)
  defp payload_bytes(_entry), do: 0

  # --- eviction -------------------------------------------------------------

  defp evict(%{bytes: bytes, byte_budget: budget} = state, acc) when bytes <= budget,
    do: {state, acc}

  defp evict(state, acc) do
    case :ets.first(@hist_idx) do
      {_seq, topic} = key ->
        {state, freed} = evict_history(state, key, topic)
        evict(state, add(acc, :history, freed))

      :"$end_of_table" ->
        evict_payload_step(state, acc)
    end
  end

  defp evict_payload_step(state, acc) do
    case :ets.first(@pay_idx) do
      {seq, topic} = key ->
        {state, freed} = evict_payload(state, key, seq, topic)
        evict(state, add(acc, :payload, freed))

      :"$end_of_table" ->
        {state, acc}
    end
  end

  defp add(acc, kind, freed) do
    Map.update!(acc, kind, fn {n, b} -> {n + 1, b + freed} end)
  end

  defp evict_history(state, key, topic) do
    [{^topic, _last_seq, count, _total}] = :ets.lookup(@topics, topic)
    {state, freed} = drop_oldest(state, topic)
    :ets.update_element(@topics, topic, {3, count - 1})
    if count - 1 <= 1, do: :ets.delete(@hist_idx, key)
    {state, freed}
  end

  defp evict_payload(state, key, seq, topic) do
    [{ekey, entry}] = :ets.lookup(@entries, {topic, seq})
    :ets.insert(@entries, {ekey, %{entry | payload: nil, evicted: true}})
    :ets.delete(@pay_idx, key)
    freed = payload_bytes(entry)
    {%{state | bytes: state.bytes - freed}, freed}
  end

  defp emit(%{history: {hn, hb}, payload: {pn, pb}}) do
    if hn > 0, do: emit_kind(:history, hn, hb)
    if pn > 0, do: emit_kind(:payload, pn, pb)
    :ok
  end

  defp emit_kind(kind, entries, bytes) do
    :telemetry.execute(
      [:mqtt_lens, :store, :evicted],
      %{entries: entries, bytes: bytes},
      %{kind: kind}
    )
  end

  defp write_stats(state) do
    :ets.insert(@meta, [
      {:stats, state.topics, state.entries, state.bytes, state.byte_budget},
      {:version, state.start, state.topics}
    ])
  end
end
