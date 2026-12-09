defmodule MqttLens.Dispatcher do
  @moduledoc """
  Batches `{topic, seq}` items and broadcasts them on `Phoenix.PubSub`.

  Every `batch_interval_ms` the Dispatcher broadcasts on `"mqtt_lens:messages"`:
  `{:mqtt_lens, :batch, items}` (at most `batch_max` items, oldest first), or
  `{:mqtt_lens, :resync}` when more than `batch_max` items arrived in the interval.
  After `batch_max` items the Dispatcher keeps only an overflow flag, so its state is bounded.
  It broadcasts one `{:mqtt_lens, :resync}` at start.

  `overloaded?/0` and `drain/0` are helpers for slow subscribers. They run in the caller.

  Spec: architecture/supervision-tree.md ("Dispatcher", "Crash reports (T17)"),
  architecture/resource-safety.md ("Process limits").
  """
  use GenServer

  @topic "mqtt_lens:messages"
  @overload_limit 50
  @resync_event [:mqtt_lens, :dispatcher, :resync]

  defstruct pubsub: MqttLens.PubSub,
            batch_max: 500,
            interval: 250,
            items: [],
            count: 0,
            overflow: false

  @doc "Start the Dispatcher. Options: `:batch_max`, `:batch_interval_ms`, `:pubsub`, `:name`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Add one item to the current batch. The topic is copied in the caller process."
  @spec push(binary(), pos_integer()) :: :ok
  def push(topic, seq) when is_binary(topic) do
    GenServer.cast(__MODULE__, {:push, :binary.copy(topic), seq})
  end

  @doc "Subscribe the calling process to the batches."
  @spec subscribe(module()) :: :ok | {:error, term()}
  def subscribe(pubsub \\ MqttLens.PubSub), do: Phoenix.PubSub.subscribe(pubsub, @topic)

  @doc "True when the mailbox of the caller holds more than 50 messages."
  @spec overloaded?() :: boolean()
  def overloaded? do
    {:message_queue_len, n} = Process.info(self(), :message_queue_len)
    n > @overload_limit
  end

  @doc "Remove all batch and resync messages from the caller mailbox. Return the count."
  @spec drain() :: non_neg_integer()
  def drain, do: drain(0)

  defp drain(count) do
    receive do
      {:mqtt_lens, :batch, _} -> drain(count + 1)
      {:mqtt_lens, :resync} -> drain(count + 1)
    after
      0 -> count
    end
  end

  # --- callbacks ------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:message_queue_data, :off_heap)

    state = %__MODULE__{
      pubsub: Keyword.get(opts, :pubsub, MqttLens.PubSub),
      batch_max: Keyword.get(opts, :batch_max, 500),
      interval: Keyword.get(opts, :batch_interval_ms, 250)
    }

    Phoenix.PubSub.broadcast(state.pubsub, @topic, {:mqtt_lens, :resync})
    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_cast({:push, _topic, _seq}, %{overflow: true} = state), do: {:noreply, state}

  def handle_cast({:push, topic, seq}, %{count: count, batch_max: max} = state) do
    if count >= max do
      {:noreply, %{state | items: [], count: 0, overflow: true}}
    else
      {:noreply, %{state | items: [{topic, seq} | state.items], count: count + 1}}
    end
  end

  # Unknown messages get a catch-all clause. A FunctionClauseError would put the
  # arguments (topics) in the stack trace of the crash report (T17).
  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(_msg, _from, state), do: {:stop, :unexpected_call, state}

  @impl true
  def handle_info(:tick, state) do
    flush(state)
    schedule(state)
    {:noreply, %{state | items: [], count: 0, overflow: false}}
  end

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
    %{batch_items: s.count, overflow: s.overflow, batch_max: s.batch_max, interval: s.interval}
  end

  defp format_state(_other), do: :redacted

  defp format_message({:"$gen_cast", {:push, t, _seq}}) when is_binary(t),
    do: {:push, %{topic_bytes: byte_size(t)}}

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

  # --- internal -------------------------------------------------------------

  defp schedule(%{interval: interval}), do: Process.send_after(self(), :tick, interval)

  defp flush(%{overflow: true} = state) do
    :telemetry.execute(@resync_event, %{count: 1}, %{})
    Phoenix.PubSub.broadcast(state.pubsub, @topic, {:mqtt_lens, :resync})
  end

  defp flush(%{items: []}), do: :ok

  defp flush(state) do
    Phoenix.PubSub.broadcast(
      state.pubsub,
      @topic,
      {:mqtt_lens, :batch, Enum.reverse(state.items)}
    )
  end
end
