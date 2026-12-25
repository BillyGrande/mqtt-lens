defmodule MqttLens.Config.Limits do
  @moduledoc """
  The `[limits]` table of `mqtt-lens.toml` and the startup checks of the limits.

  `load!/1` takes the parsed settings (string keys). It returns a map with the
  8 limit keys as atoms and the derived `max_packet_bytes`. On any problem it
  raises `MqttLens.Config.Error` with all errors in one message.

  Spec: architecture/resource-safety.md (limits table, startup checks).
  """

  alias MqttLens.Config.Error

  @overhead_bytes 640
  @packet_margin_bytes 1_024

  # {key, default, min, max}
  @keys [
    {:max_topics, 50_000, 1, 1_000_000},
    {:max_topic_bytes, 1_024, 16, 65_535},
    {:max_payload_bytes, 262_144, 1_024, 16_777_216},
    {:history_per_topic, 50, 1, 1_000},
    {:byte_budget, 268_435_456, 1_048_576, 17_179_869_184},
    {:batch_max, 500, 1, 10_000},
    {:batch_interval_ms, 250, 50, 5_000},
    {:ingest_queue_max, 1_000, 100, 1_000_000}
  ]

  @doc "Fixed overhead in bytes that the Store counts for each entry."
  @spec overhead_bytes() :: pos_integer()
  def overhead_bytes, do: @overhead_bytes

  @doc "Margin in bytes that is added to a packet for the header."
  @spec packet_margin_bytes() :: pos_integer()
  def packet_margin_bytes, do: @packet_margin_bytes

  @doc "Validate the `[limits]` table of `settings` and return the limits map."
  @spec load!(map()) :: map()
  def load!(settings) when is_map(settings) do
    case Map.get(settings, "limits", %{}) do
      table when is_map(table) -> build!(table)
      _ -> fail!(["limits must be a table"])
    end
  end

  def load!(_settings), do: fail!(["settings must be a table"])

  defp build!(table) do
    known = Enum.map(@keys, fn {key, _, _, _} -> Atom.to_string(key) end)

    unknown =
      for key <- Map.keys(table), key not in known do
        "unknown setting limits.#{inspect_key(key)}"
      end

    results = Enum.map(@keys, &value(table, &1))
    errors = unknown ++ for({:error, message} <- results, do: message)

    if errors != [], do: fail!(errors)

    limits = Map.new(for {:ok, key, value} <- results, do: {key, value})

    case check_errors(limits) do
      [] -> Map.put(limits, :max_packet_bytes, max_packet_bytes(limits))
      errors -> fail!(errors)
    end
  end

  defp fail!(errors),
    do: raise(Error, "invalid configuration:\n" <> Enum.map_join(errors, "\n", &("  - " <> &1)))

  defp value(table, {key, default, min, max}) do
    name = Atom.to_string(key)

    case Map.fetch(table, name) do
      :error ->
        {:ok, key, default}

      {:ok, value} when is_integer(value) and value >= min and value <= max ->
        {:ok, key, value}

      {:ok, _} ->
        {:error, "limits.#{name} must be an integer from #{min} to #{max}"}
    end
  end

  defp max_packet_bytes(limits),
    do: limits.max_payload_bytes + limits.max_topic_bytes + @packet_margin_bytes

  defp check_errors(limits) do
    floor =
      limits.max_topics * (2 * @overhead_bytes + 2 * limits.max_topic_bytes) +
        (@overhead_bytes + limits.max_topic_bytes + limits.max_payload_bytes)

    packet = max_packet_bytes(limits)

    check1 =
      if limits.byte_budget >= floor,
        do: [],
        else: [
          "limits.byte_budget (#{limits.byte_budget}) is below the store floor #{floor} " <>
            "of max_topics (#{limits.max_topics}) and max_topic_bytes " <>
            "(#{limits.max_topic_bytes}); raise byte_budget or lower them"
        ]

    check2 =
      if limits.ingest_queue_max * packet <= limits.byte_budget,
        do: [],
        else: [
          "limits.ingest_queue_max (#{limits.ingest_queue_max}) x max_packet_bytes " <>
            "(#{packet}) is above byte_budget (#{limits.byte_budget}); " <>
            "lower ingest_queue_max or raise byte_budget"
        ]

    check1 ++ check2
  end

  defp inspect_key(key) when is_binary(key), do: key
  defp inspect_key(key), do: inspect(key)
end
