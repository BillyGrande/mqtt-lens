defmodule MqttLensWeb.LiveEvents do
  @moduledoc """
  The allow-list of LiveView events (authorization.md, "LiveView event rule", T4).

  LiveView events are client input. A LiveView calls `check/3` before it uses an
  event name or a parameter. This module is pure, apart from the `authz_denied` log.
  It does not check if a topic is visible: the caller does that with `MqttLens.Authz`.

  A valid event gives a fixed atom and a map with only the expected string keys. Each
  value is valid UTF-8 of at most 1 024 bytes. The one exception is `payload` of
  `prepare_publish`, with at most 16 384 bytes (features/publish.md, P4.3). No atom is made
  from input.

  This module knows the send events also while sending is off. `TopicsLive` then treats
  them as unknown events.

  ## Keys that LiveView adds

  These keys are dropped, and their values are never read. Each event drops only the
  keys of the binding that `TopicsLive` uses for it. All other extra keys reject the
  event.

  | Binding | Events | Dropped keys |
  |---|---|---|
  | `phx-click` | `select_topic`, `expand_node`, `pause`, `resume`, `release`, `collapse_list`, `expand_list`, `highlight_on`, `highlight_off`, `set_view` | `value` (the `.value` property of the clicked element, if it has one) |
  | `JS.push` of the message list | `hold` | `value` (the list element has none) |
  | `phx-change` and `phx-submit` of the filter form | `set_filter` | `_target`, `_unused_filter` |
  | `phx-submit` of the send form | `prepare_publish` | `_unused_topic`, `_unused_payload` |
  | `phx-click` of a button of the confirmation | `confirm_publish`, `cancel_publish` | `value` |

  `select_topic` gets `topic`, `expand_node` gets `node` and `set_view` gets `view`
  from `phx-value-*` attributes, and `confirm_publish` gets `draft` in the same way.
  `set_filter` gets `filter` from the input with that name, and `prepare_publish` gets
  `topic` and `payload` in the same way. A submit button of a form must have no `name`.

  ## Log

  A rejected event logs `authz_denied` with the `sub`, the event name (or `unknown`)
  and a fixed reason. It never logs a parameter, a key or an unknown event name.
  """

  require Logger

  @max_bytes 1_024
  @max_payload_bytes 16_384
  @views ["text", "json", "hex"]

  @click_keys ["value"]
  @filter_form_keys ["_target", "_unused_filter"]
  @send_form_keys ["_unused_topic", "_unused_payload"]

  # Event name => {event key, expected parameter keys, keys that LiveView adds}.
  @events %{
    "select_topic" => {:select_topic, ["topic"], @click_keys},
    "expand_node" => {:expand_node, ["node"], @click_keys},
    "set_filter" => {:set_filter, ["filter"], @filter_form_keys},
    "pause" => {:pause, [], @click_keys},
    "resume" => {:resume, [], @click_keys},
    "hold" => {:hold, [], @click_keys},
    "release" => {:release, [], @click_keys},
    "collapse_list" => {:collapse_list, [], @click_keys},
    "expand_list" => {:expand_list, [], @click_keys},
    "highlight_on" => {:highlight_on, [], @click_keys},
    "highlight_off" => {:highlight_off, [], @click_keys},
    "set_view" => {:set_view, ["view"], @click_keys},
    "prepare_publish" => {:prepare_publish, ["topic", "payload"], @send_form_keys},
    "confirm_publish" => {:confirm_publish, ["draft"], @click_keys},
    "cancel_publish" => {:cancel_publish, [], @click_keys}
  }

  @type event_key ::
          :select_topic
          | :expand_node
          | :set_filter
          | :pause
          | :resume
          | :hold
          | :release
          | :collapse_list
          | :expand_list
          | :highlight_on
          | :highlight_off
          | :set_view
          | :prepare_publish
          | :confirm_publish
          | :cancel_publish
  @type reason ::
          :unknown_event
          | :bad_params
          | :unexpected_key
          | :missing_key
          | :bad_type
          | :too_long
          | :bad_encoding
          | :bad_value
  @type result :: {:ok, event_key(), %{String.t() => String.t()}} | {:error, reason()}

  @doc """
  Checks an event name and its parameters. It does not log. A LiveView uses `check/3`.
  """
  @spec check(term(), term()) :: result()
  def check(event, params) do
    case Map.fetch(@events, event) do
      {:ok, rule} -> check_params(rule, params)
      :error -> {:error, :unknown_event}
    end
  end

  @doc """
  Same result as `check/2`. A rejected event also logs `authz_denied` for `sub`.
  `sub` comes from the session, never from the event.
  """
  @spec check(term(), term(), String.t()) :: result()
  def check(event, params, sub) do
    case check(event, params) do
      {:error, reason} = error ->
        log_denied(sub, label(event), reason)
        error

      ok ->
        ok
    end
  end

  defp check_params({event_key, keys, dropped}, params) when is_map(params) do
    params = Map.drop(params, dropped)

    cond do
      Map.keys(params) -- keys != [] -> {:error, :unexpected_key}
      keys -- Map.keys(params) != [] -> {:error, :missing_key}
      true -> check_values(event_key, params)
    end
  end

  defp check_params(_rule, _params), do: {:error, :bad_params}

  defp check_values(event_key, values) do
    case Enum.find_value(values, &value_error(event_key, &1)) do
      nil -> {:ok, event_key, values}
      reason -> {:error, reason}
    end
  end

  # The size check comes first, so a long value is not scanned.
  defp value_error(event_key, {key, value}) do
    cond do
      not is_binary(value) -> :bad_type
      byte_size(value) > max_bytes(event_key, key) -> :too_long
      not String.valid?(value) -> :bad_encoding
      key == "view" and value not in @views -> :bad_value
      true -> nil
    end
  end

  defp max_bytes(:prepare_publish, "payload"), do: @max_payload_bytes
  defp max_bytes(_event_key, _key), do: @max_bytes

  # An event name goes into the log only if it is in the allow-list.
  defp label(event) when is_map_key(@events, event), do: event
  defp label(_event), do: "unknown"

  # The text starts with the event name, because the console format does not
  # print the event key. The key is for log handlers.
  defp log_denied(sub, label, reason) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.info("authz_denied sub=#{inspect(sub)} event=#{label} reason=#{reason}",
      event: :authz_denied
    )
  end
end
