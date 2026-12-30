defmodule MqttLensWeb.Telemetry.Exporter do
  @moduledoc """
  The metrics of GET /metrics in the Prometheus text format 0.0.4
  (architecture/observability.md).

  The telemetry handlers run in the process that sends the event. They only add to
  counters in a public ETS table, so no event sends a message. `MqttLensWeb.Telemetry`
  owns the table. The gauges are read at the time of the scrape; a scrape does not
  call the `Store` or the `Broker` and does not read the tables with topics.

  No metric has a topic, a payload, an address or another external value. The label
  values are fixed: the atoms of the events, or `other`.

  The two metrics of sending are in the text only when sending is on. Their counter has no
  series `other`: a result that is not in its list is not counted.
  """

  alias MqttLens.Config.Limits
  alias MqttLens.Publisher
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits

  @table __MODULE__
  # The pid of the sender of the last :up event. It stays when the telemetry
  # supervisor starts again. A local pid is one word, so an update is cheap.
  @broker {__MODULE__, :broker}

  @reasons [
    :queue_full,
    :topic_too_long,
    :topic_invalid,
    :max_topics,
    :store_timeout,
    :store_down
  ]
  @kinds [:history, :payload]
  @results [:sent, :refused, :unknown]

  @events [
    [:mqtt_lens, :ingest, :stored],
    [:mqtt_lens, :ingest, :dropped],
    [:mqtt_lens, :store, :evicted],
    [:mqtt_lens, :dispatcher, :resync],
    [:mqtt_lens, :broker, :connection],
    [:mqtt_lens, :publish, :request]
  ]

  @doc "Makes the counter table. The calling process owns it."
  @spec new_table() :: :ok
  def new_table do
    :ets.new(@table, [:named_table, :public, {:write_concurrency, true}])
    :ok
  end

  @doc "Attaches the handler of the events."
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach_many(__MODULE__, @events, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  # :telemetry detaches a handler that fails, so no error leaves this function. The
  # table is missing while the telemetry supervisor is stopped.
  def handle_event(event, measurements, metadata, _config) do
    record(event, measurements, metadata)
  catch
    _kind, _reason -> :ok
  end

  defp record([:mqtt_lens, :ingest, :stored], measurements, _metadata) do
    add(:stored_messages, measurements[:count])
    add(:stored_bytes, measurements[:bytes])
  end

  defp record([:mqtt_lens, :ingest, :dropped], measurements, metadata),
    do: add({:dropped, label(metadata[:reason], @reasons)}, measurements[:count])

  defp record([:mqtt_lens, :store, :evicted], measurements, metadata) do
    kind = label(metadata[:kind], @kinds)
    add({:evicted_entries, kind}, measurements[:entries])
    add({:evicted_bytes, kind}, measurements[:bytes])
  end

  defp record([:mqtt_lens, :dispatcher, :resync], measurements, _metadata),
    do: add(:resyncs, measurements[:count])

  defp record([:mqtt_lens, :broker, :connection], _measurements, %{state: :up}),
    do: :persistent_term.put(@broker, self())

  # Only the sender of the :up event can end its connection.
  defp record([:mqtt_lens, :broker, :connection], _measurements, %{state: :down}) do
    if :persistent_term.get(@broker, nil) == self(), do: :persistent_term.put(@broker, nil)
    :ok
  end

  defp record([:mqtt_lens, :publish, :request], measurements, %{result: result})
       when result in @results,
       do: add({:publish_requests, result}, measurements[:count])

  defp record(_event, _measurements, _metadata), do: :ok

  defp label(value, known), do: if(value in known, do: value, else: :other)

  defp add(key, number) when is_integer(number) and number >= 0 do
    :ets.update_counter(@table, key, number, {key, 0})
    :ok
  end

  defp add(_key, _number), do: :ok

  @doc "The text of GET /metrics."
  @spec render() :: iodata()
  def render do
    Enum.map(metrics(), fn {name, type, help, series} ->
      [
        "# HELP #{name} #{help}\n",
        "# TYPE #{name} #{type}\n",
        Enum.map(series, fn {labels, value} -> "#{name}#{labels} #{value}\n" end)
      ]
    end)
  end

  defp metrics do
    stats = Store.stats()
    limits = Application.get_env(:mqtt_lens, :limits) || Limits.load!(%{})

    [
      counter("ingest_stored_messages_total", "Messages stored.", :stored_messages),
      counter("ingest_stored_bytes_total", "Bytes of the stored messages.", :stored_bytes),
      counter(
        "ingest_dropped_messages_total",
        "Messages dropped.",
        "reason",
        :dropped,
        @reasons
      ),
      counter(
        "store_evicted_entries_total",
        "Entries evicted from the store.",
        "kind",
        :evicted_entries,
        @kinds
      ),
      counter(
        "store_evicted_bytes_total",
        "Bytes evicted from the store.",
        "kind",
        :evicted_bytes,
        @kinds
      ),
      counter("dispatcher_resyncs_total", "Resyncs of the dispatcher.", :resyncs),
      gauge("broker_connected", "1 if the broker connection is up.", broker_connected()),
      gauge("store_topics", "Topics in the store.", stats.topics),
      gauge("store_topics_limit", "Limit of the topics.", limits.max_topics),
      gauge("store_entries", "Entries in the store.", stats.entries),
      gauge(
        "store_entries_limit",
        "Limit of the entries.",
        limits.max_topics * limits.history_per_topic
      ),
      gauge("store_bytes", "Bytes in the store.", stats.bytes),
      gauge("store_bytes_limit", "Byte budget of the store.", limits.byte_budget),
      gauge("live_sockets", "LiveView sockets.", LiveLimits.socket_count()),
      gauge("vm_atoms", "Atoms of the VM.", :erlang.system_info(:atom_count)),
      gauge("vm_processes", "Processes of the VM.", :erlang.system_info(:process_count)),
      gauge("vm_memory_bytes", "Total memory of the VM.", :erlang.memory(:total))
    ] ++ publish_metrics(Application.get_env(:mqtt_lens, :publish))
  end

  defp publish_metrics(%{enabled: true}) do
    series =
      for value <- @results, do: {~s({result="#{value}"}), count({:publish_requests, value})}

    connected = if Publisher.status() == :connected, do: 1, else: 0

    [
      {"mqtt_lens_publish_requests_total", "counter", "Results of the requests to send.", series},
      gauge("publish_connected", "1 if the send connection is up.", connected)
    ]
  end

  defp publish_metrics(_config), do: []

  defp gauge(name, help, value), do: {"mqtt_lens_" <> name, "gauge", help, [{"", value}]}

  defp counter(name, help, key),
    do: {"mqtt_lens_" <> name, "counter", help, [{"", count(key)}]}

  # All series of a label are there from the start, so their number does not change.
  defp counter(name, help, label, key, values) do
    series =
      for value <- values ++ [:other], do: {~s({#{label}="#{value}"}), count({key, value})}

    {"mqtt_lens_" <> name, "counter", help, series}
  end

  # 0 while the telemetry supervisor starts again.
  defp count(key) do
    :ets.lookup_element(@table, key, 2, 0)
  rescue
    ArgumentError -> 0
  end

  # A Broker that crashes sends no :down event, so its process must be alive.
  defp broker_connected do
    case :persistent_term.get(@broker, nil) do
      pid when is_pid(pid) -> if Process.alive?(pid), do: 1, else: 0
      nil -> 0
    end
  end
end
