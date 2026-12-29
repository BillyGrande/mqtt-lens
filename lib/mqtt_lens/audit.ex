defmodule MqttLens.Audit do
  @moduledoc """
  Writes the audit lines of sending to standard output (features/publish.md, section 6).

  One event is one JSON object on one line, in ASCII only. A line does not go through the
  `Logger`, because the overload protection of the `Logger` can drop lines with no error.

  The process does not wait for the device: it sends the write requests of the Erlang I/O
  protocol itself and reads the answers as messages. At most 10 requests wait in the device,
  and a limited number of lines wait for a free place. Each line has a time limit of 1 s.

  A failure gives `{:error, :audit_failed}` and the log event `publish_audit_failed`, with
  only the `send_id` and the line (`start` or `result`). The payload is in no line: the line
  has `payload_mac`, an HMAC with a key that has no other use.

  Refusals with `rate_limited` of one `sub` give one line at the end of a time window, with
  their number in `count` (P6.8).
  """
  use GenServer

  require Logger

  alias MqttLens.Authz.Topic
  alias MqttLens.Display

  @timeout_ms 1_000
  # Only for a writer that does not answer at all.
  @call_timeout_ms @timeout_ms + 500
  @window_ms 60_000
  @max_in_device 10
  @max_waiting 1_000
  @max_topic_bytes 1_024
  @min_secret_bytes 64
  @key_label "mqtt-lens publish audit payload_mac v1"

  # The reasons of features/publish.md, section 4. `audit_failed` has no line (P6.6).
  @reasons [
    :draft_missing,
    :draft_expired,
    :sending_off,
    :session_ended,
    :window_closed,
    :topic_invalid,
    :payload_too_large,
    :not_permitted,
    :topic_not_allowed,
    :rate_limited_total,
    :rate_limited,
    :not_connected,
    :expired,
    :check_failed
  ]

  @typedoc "The values of one event. `publish_start` ignores `result` and `reason`."
  @type fields :: %{
          required(:send_id) => <<_::128>>,
          required(:sub) => String.t() | nil,
          required(:session_ref) => String.t() | nil,
          required(:roles) => [String.t()] | nil,
          required(:topic) => binary() | nil,
          required(:payload) => binary() | nil,
          required(:stage) => :prepare | :confirm,
          required(:anonymous) => boolean(),
          optional(:result) => :sent | :refused | :unknown,
          optional(:reason) => atom()
        }

  @doc """
  Start the writer. Options: `:name`, `:device` (a pid or a registered name), `:secret_key_base`
  (default: the value of the endpoint) and `:rate_limited_window_ms`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "A new `send_id` of 128 random bits."
  @spec new_send_id() :: <<_::128>>
  def new_send_id, do: :crypto.strong_rand_bytes(16)

  @doc "Write the `publish_start` line. Do not send when the result is not `:ok` (P6.6)."
  @spec publish_start(fields(), GenServer.server()) :: :ok | {:error, :audit_failed}
  def publish_start(fields, server \\ __MODULE__), do: call(server, :start, fields)

  @doc """
  Write the `publish_result` line. A `rate_limited` refusal gives `:ok` at once, and its line
  comes at the end of the window.
  """
  @spec publish_result(fields(), GenServer.server()) :: :ok | {:error, :audit_failed}
  def publish_result(fields, server \\ __MODULE__), do: call(server, :result, fields)

  # The caller logs the failure, so that there is one event also when the writer is gone.
  # The exit reason of a call has the request, thus it is dropped here.
  defp call(server, line, fields) do
    deadline = System.monotonic_time(:millisecond) + @timeout_ms

    case GenServer.call(server, {line, fields, deadline}, @call_timeout_ms) do
      :ok -> :ok
      :error -> failed(fields, line)
    end
  catch
    :exit, _reason -> failed(fields, line)
  end

  defp failed(%{send_id: send_id}, line) do
    log_failure(send_id, line)
    {:error, :audit_failed}
  end

  defp log_failure(send_id, line) do
    hex = Base.encode16(send_id, case: :lower)

    # The project form for an event key: the console format does not print it.
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.error("publish_audit_failed send_id=#{hex} line=#{line}",
      event: :publish_audit_failed
    )
  end

  # --- server -------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    secret =
      Keyword.get_lazy(opts, :secret_key_base, fn ->
        MqttLensWeb.Endpoint.config(:secret_key_base)
      end)

    if is_binary(secret) and byte_size(secret) >= @min_secret_bytes do
      # For terminate/2: a stop writes the refusals that wait.
      Process.flag(:trap_exit, true)

      {:ok,
       %{
         device: Keyword.get(opts, :device, :user),
         key: :crypto.mac(:hmac, :sha256, secret, @key_label),
         window_ms: Keyword.get(opts, :rate_limited_window_ms, @window_ms),
         # The lines that are not yet in the device, oldest first.
         waiting: :gb_trees.empty(),
         # The requests in the device: monitor reference => {id, owner}.
         in_device: %{},
         next_id: 0,
         # P6.8: sub => the first refusal of the window and the number of refusals.
         limited: %{}
       }}
    else
      {:stop, :secret_key_base_missing}
    end
  end

  @impl true
  def handle_call({line, fields, deadline}, from, state) do
    entries = entries(line, fields, state.key)

    if line == :result and fields.reason == :rate_limited do
      {:reply, :ok, count_refusal(state, fields.sub, fields.send_id, entries)}
    else
      {:noreply, submit(state, encode(entries), {:caller, from}, deadline)}
    end
  rescue
    # No detail: an exception can have the values of the event.
    _error -> {:reply, :error, state}
  end

  @impl true
  def handle_info({:io_reply, ref, reply}, %{in_device: in_device} = state)
      when is_map_key(in_device, ref) do
    {{id, owner}, in_device} = Map.pop!(in_device, ref)
    Process.demonitor(ref, [:flush])
    finish(owner, id, if(reply == :ok, do: :ok, else: :error))
    {:noreply, dispatch(%{state | in_device: in_device})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {{id, owner}, in_device} = Map.pop!(state.in_device, ref)
    finish(owner, id, :error)
    {:noreply, dispatch(%{state | in_device: in_device})}
  end

  # The time limit of one line. A line that waits is dropped. A line in the device keeps its
  # place until the device answers, because it uses memory there.
  def handle_info({:deadline, id}, state) do
    case :gb_trees.take_any(id, state.waiting) do
      {{_line, owner}, waiting} ->
        finish(owner, id, :error)
        {:noreply, %{state | waiting: waiting}}

      :error ->
        {:noreply, %{state | in_device: expire(state.in_device, id)}}
    end
  end

  def handle_info({:window_end, sub}, state) do
    {refusals, limited} = Map.pop!(state.limited, sub)
    {:noreply, write_refusals(%{state | limited: limited}, refusals)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    state.limited
    |> Map.values()
    |> Enum.reduce(%{state | limited: %{}}, &write_refusals(&2, &1))
    |> drain()
  end

  # A crash report and :sys.get_status show no key and no value of an event.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, _state} -> {:state, :redacted}
      {:message, _message} -> {:message, :redacted}
      {:log, _log} -> {:log, []}
      other -> other
    end)
  end

  # At the stop: wait for the answers, at most until the time limits of the lines are over.
  defp drain(%{in_device: in_device, waiting: waiting} = state) do
    if Enum.any?(in_device, fn {_ref, {_id, owner}} -> owner end) or
         not :gb_trees.is_empty(waiting) do
      receive do
        {:io_reply, _, _} = message -> drain(info(message, state))
        {:DOWN, _, :process, _, _} = message -> drain(info(message, state))
        {:deadline, _} = message -> drain(info(message, state))
      end
    else
      state
    end
  end

  defp info(message, state) do
    {:noreply, state} = handle_info(message, state)
    state
  end

  # --- write requests -------------------------------------------------------------------------

  # `owner` gets the result: {:caller, from}, or {:refusals, send_id} for a line with a count.
  defp submit(state, line, owner, deadline) do
    id = state.next_id
    state = %{state | next_id: id + 1}

    if :gb_trees.size(state.waiting) < @max_waiting do
      # Not cancelled: the time limit of a line that is done changes nothing.
      Process.send_after(self(), {:deadline, id}, deadline, abs: true)
      waiting = :gb_trees.insert(id, {line, owner}, state.waiting)
      dispatch(%{state | waiting: waiting})
    else
      finish(owner, id, :error)
      state
    end
  end

  defp dispatch(state) do
    if map_size(state.in_device) < @max_in_device and not :gb_trees.is_empty(state.waiting) do
      {id, {line, owner}, waiting} = :gb_trees.take_smallest(state.waiting)
      dispatch(write(%{state | waiting: waiting}, id, line, owner))
    else
      state
    end
  end

  # A named device is looked up at each write. A device that is gone gives an error.
  defp write(%{device: device} = state, id, line, owner) do
    case if(is_pid(device), do: device, else: Process.whereis(device)) do
      nil ->
        finish(owner, id, :error)
        state

      pid ->
        ref = Process.monitor(pid)
        send(pid, {:io_request, self(), ref, {:put_chars, :unicode, line}})
        put_in(state.in_device[ref], {id, owner})
    end
  end

  # The owner is nil after its time limit: a late answer changes nothing.
  defp finish(nil, _id, _result), do: :ok
  defp finish({:caller, from}, _id, result), do: GenServer.reply(from, result)
  defp finish({:refusals, _send_id}, _id, :ok), do: :ok
  defp finish({:refusals, send_id}, _id, :error), do: log_failure(send_id, :result)

  defp expire(in_device, id) do
    Map.new(in_device, fn
      {ref, {^id, owner}} ->
        finish(owner, id, :error)
        {ref, {id, nil}}

      other ->
        other
    end)
  end

  # --- rate_limited refusals (P6.8) -----------------------------------------------------------

  defp count_refusal(state, sub, send_id, entries) do
    case state.limited do
      %{^sub => {first_id, first, count}} ->
        put_in(state.limited[sub], {first_id, first, count + 1})

      _none ->
        # A line that cannot be in JSON fails now, not at the end of the window.
        _line = encode(entries)
        Process.send_after(self(), {:window_end, sub}, state.window_ms)
        put_in(state.limited[sub], {send_id, entries, 1})
    end
  end

  defp write_refusals(state, {send_id, entries, count}) do
    line = encode(entries ++ [count: count])
    deadline = System.monotonic_time(:millisecond) + @timeout_ms
    submit(state, line, {:refusals, send_id}, deadline)
  end

  # --- the line -------------------------------------------------------------------------------

  defp entries(line, %{send_id: <<_::128>> = send_id, payload: payload} = fields, key) do
    [
      event: "publish_#{line}",
      send_id: Base.encode16(send_id, case: :lower),
      time: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601(),
      sub: fields.sub,
      session_ref: fields.session_ref,
      roles: fields.roles,
      topic: valid_topic(fields.topic),
      size: payload && byte_size(payload),
      qos: 0,
      retain: false,
      stage: fields.stage,
      payload_mac: payload && mac(key, send_id <> payload),
      anonymous: fields.anonymous
    ] ++ outcome(line, fields)
  end

  defp outcome(:start, _fields), do: []

  defp outcome(:result, %{result: :refused, reason: reason}) when reason in @reasons,
    do: [result: :refused, reason: reason]

  defp outcome(:result, %{result: result, reason: nil}) when result in [:sent, :unknown],
    do: [result: result, reason: nil]

  defp mac(key, data),
    do: :hmac |> :crypto.mac(:sha256, key, data) |> Base.encode16(case: :lower)

  # P4.1: a topic that is not valid is not in the line (P6.3).
  defp valid_topic(topic) do
    if is_binary(topic) and byte_size(topic) <= @max_topic_bytes and
         Topic.validate_topic(topic) == :ok and not String.starts_with?(topic, "$") and
         Display.sanitize(topic) == topic,
       do: topic
  end

  # ASCII only, thus the line does not depend on the locale of the device (P6.5). Jason does
  # not escape DEL, and DEL can only be in a string.
  defp encode(entries) do
    json = entries |> Jason.OrderedObject.new() |> Jason.encode!(escape: :unicode_safe)
    String.replace(json, <<0x7F>>, "\\u007F") <> "\n"
  end
end
