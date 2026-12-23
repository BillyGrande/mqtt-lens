defmodule MqttLensWeb.Telemetry.DropLog do
  @moduledoc """
  The log event `store_limit` (architecture/resource-safety.md, "Store limits").

  For each reason of a dropped message there is at most one line per minute. It has the
  reason and the number of drops since the last line of this reason, and no topic and no
  payload. The first drop gives a line at once. Drops after the last line show with a
  later drop of the same reason.

  The telemetry handler runs in the process that sends the event. The state is in a
  public ETS table that `MqttLensWeb.Telemetry` owns.

  Config: `config :mqtt_lens, MqttLensWeb.Telemetry.DropLog, clock: fun`, a function
  that gives the time in ms, read at run time.
  """

  require Logger

  @table __MODULE__
  @interval_ms 60_000
  @event [:mqtt_lens, :ingest, :dropped]

  @reasons [
    :queue_full,
    :topic_too_long,
    :topic_invalid,
    :max_topics,
    :store_timeout,
    :store_down
  ]

  @doc "Makes the state table. The calling process owns it."
  @spec new_table() :: :ok
  def new_table do
    :ets.new(@table, [:named_table, :public, {:write_concurrency, true}])
    :ok
  end

  @doc "Attaches the handler of the drop events."
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach(__MODULE__, @event, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  # :telemetry detaches a handler that fails, so no error leaves this function.
  def handle_event(_event, %{count: count}, metadata, _config)
      when is_integer(count) and count > 0 do
    reason = metadata[:reason]
    record(if(reason in @reasons, do: reason, else: :other), count)
  catch
    _kind, _reason -> :ok
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  defp record(reason, count) do
    pending = {:pending, reason}
    :ets.update_counter(@table, pending, count, {pending, 0})

    if claim_line?({:last, reason}, now()) do
      # Reads the number and sets it to 0 in one atomic step.
      [dropped, _zero] = :ets.update_counter(@table, pending, [{2, 0}, {2, 0, 0, 0}])
      log(reason, dropped)
    end

    :ok
  end

  # True for only one process in each interval: the compare and the write of the time
  # of the last line are one atomic step.
  defp claim_line?(key, now) do
    case :ets.lookup(@table, key) do
      [] ->
        :ets.insert_new(@table, {key, now})

      [{^key, last}] when now - last >= @interval_ms ->
        match = [{{key, last}, [], [{:const, {key, now}}]}]
        :ets.select_replace(@table, match) == 1

      _recent ->
        false
    end
  end

  # The console format does not print the metadata, so the text has the values too.
  defp log(reason, dropped) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.warning("store_limit reason=#{reason} dropped=#{dropped}",
      event: :store_limit,
      reason: reason,
      dropped: dropped
    )
  end

  defp now do
    clock =
      :mqtt_lens
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:clock, fn -> System.monotonic_time(:millisecond) end)

    clock.()
  end
end
