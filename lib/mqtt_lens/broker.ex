defmodule MqttLens.Broker do
  @moduledoc """
  The subscribe-only MQTT client process and the ingest checks.

  The `Broker` starts one client (`MqttLens.Broker.Client`), subscribes to each root of
  `subscribe_roots` with QoS 0 and gets `{:publish, msg}` messages. For each PUBLISH it checks
  the mailbox length, the topic length and the topic form. Then it calls `Store.put/1` and, if
  the store keeps the message, `Dispatcher.push/2`. A message that fails a check is dropped and
  counted with the `[:mqtt_lens, :ingest, :dropped]` telemetry event.

  The `Broker` owns the reconnect: exponential backoff from 1 s to 60 s with full jitter. The
  retry count goes back to 0 only after a connection stayed up, with a successful subscribe,
  for 60 s without a break. Thus a connection that fails soon after connect and subscribe does
  not make a fast reconnect loop. The `Broker` never publishes and sets no Will message.

  Options of `start_link/1`: `:broker` (the map of `MqttLens.Config.Broker.load!/2`),
  `:limits` (the map of `MqttLens.Config.Limits.load!/1`), `:store` (a module with `put/1`),
  `:dispatcher` (a module with `push/2`), `:client` (default the emqtt adapter) and `:name`.

  No topic, payload or password goes into a log, into the state shown by `format_status/1`, or
  into a telemetry event.

  ## Readable state

  `status/0` gives the state of the `Broker` with the name `MqttLens.Broker`, and
  `subscribe_status/0` gives each change of it. The state is in an ETS table that the `Broker`
  owns, so a read sends no message to the `Broker`, and the state ends with the process.
  A `Broker` with another name has no readable state.

  `partly_refused?/0` says if the broker refused a part of the roots at the last subscribe of
  the connection that is up. It is a second row of the same table, and it holds only `true` or
  `false`. It changes only together with the state, so it has no message of its own.

  Spec: features/broker-ingest.md, architecture/supervision-tree.md ("Crash reports (T17)"),
  architecture/resource-safety.md ("Ingest byte bound", "Telemetry events").
  """

  use GenServer

  require Logger

  alias MqttLens.Authz.Topic
  alias MqttLens.Config.Files

  @dropped [:mqtt_lens, :ingest, :dropped]
  @connection [:mqtt_lens, :broker, :connection]

  @backoff_min 1_000
  @backoff_max 60_000
  # A connection that is up for this time resets the retry count.
  @stable_ms 60_000
  @connect_timeout_s 10

  @status_table __MODULE__
  @status_topic "broker_status"

  defstruct [
    :broker,
    :store,
    :dispatcher,
    :client_mod,
    :max_topic_bytes,
    :max_packet_bytes,
    :queue_max,
    # True for the Broker whose state status/0 reads.
    readable: false,
    client: nil,
    connection: :down,
    attempt: 0,
    # Identifies the connection that is up, in the message of its stable timer.
    stable_ref: nil,
    dropping: false,
    received: 0,
    dropped: 0
  ]

  @doc "Start the Broker. See the moduledoc for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @typedoc "The state of the connection, with no detail of the broker."
  @type status :: :connected | :refused | :not_connected

  @doc """
  The state of the connection. It never waits for the `Broker`.

    * `:connected`: the connection is up and the broker accepted one root or more.
    * `:refused`: the broker refused all roots at the last subscribe.
    * `:not_connected`: all other states, also with no `Broker` process.
  """
  @spec status() :: status()
  def status do
    case :ets.lookup(@status_table, :status) do
      [{:status, status}] -> status
      [] -> :not_connected
    end
  rescue
    ArgumentError -> :not_connected
  end

  @doc """
  `true` when the connection is up and, at its subscribe, the broker accepted one root or more
  and refused one or more. `false` in all other states, also with no `Broker` process. It never
  waits for the `Broker`. A second read after `status/0` is not one read with it: use the value
  only when `status/0` gave `:connected`.
  """
  @spec partly_refused?() :: boolean()
  def partly_refused? do
    case :ets.lookup(@status_table, :partly_refused) do
      [{:partly_refused, partly}] -> partly
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Subscribe the calling process to the `{:broker_status, status}` messages of the changes."
  @spec subscribe_status() :: :ok | {:error, term()}
  def subscribe_status, do: Phoenix.PubSub.subscribe(MqttLens.PubSub, @status_topic)

  @doc """
  The reconnect delay in ms for the retry `attempt` (0 is the first retry): a random integer
  from 0 to `min(60 000, 1 000 * 2 ^ attempt)` (full jitter).
  """
  @spec backoff(non_neg_integer()) :: non_neg_integer()
  def backoff(attempt) when is_integer(attempt) and attempt >= 0 do
    cap = min(@backoff_max, @backoff_min * Integer.pow(2, min(attempt, 20)))
    :rand.uniform(cap + 1) - 1
  end

  # --- callbacks ------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:message_queue_data, :off_heap)

    limits = Keyword.fetch!(opts, :limits)

    state = %__MODULE__{
      broker: Keyword.fetch!(opts, :broker),
      store: Keyword.fetch!(opts, :store),
      dispatcher: Keyword.fetch!(opts, :dispatcher),
      client_mod: Keyword.get(opts, :client, MqttLens.Broker.Client.Emqtt),
      max_topic_bytes: limits.max_topic_bytes,
      max_packet_bytes: limits.max_packet_bytes,
      queue_max: limits.ingest_queue_max,
      readable: Keyword.get(opts, :name, __MODULE__) == __MODULE__
    }

    if state.readable do
      :ets.new(@status_table, [:named_table, :protected, read_concurrency: true])
      :ets.insert(@status_table, [{:status, :not_connected}, {:partly_refused, false}])
    end

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_info({:publish, %{topic: topic, payload: payload} = msg}, state)
      when is_binary(topic) and is_binary(payload) do
    {:noreply, ingest(msg, %{state | received: state.received + 1})}
  end

  def handle_info({:disconnected, reason_code, _properties}, %{client: client} = state)
      when is_pid(client) and is_integer(reason_code) do
    {:noreply, lost(state, code_reason(reason_code), reason_code)}
  end

  def handle_info({:EXIT, pid, reason}, %{client: pid} = state) when is_pid(pid) do
    {:noreply, lost(state, exit_reason(reason), nil)}
  end

  def handle_info(:reconnect, %{client: nil} = state), do: {:noreply, connect(state)}

  # The reference must be the one of the connection that is up now: the timer of a lost
  # connection has no effect.
  def handle_info({:stable, ref}, %{stable_ref: ref} = state) when is_reference(ref),
    do: {:noreply, %{state | attempt: 0, stable_ref: nil}}

  # Unknown messages, and the exit of a client that is already closed, get no reaction. A
  # FunctionClauseError would put the arguments (topics) in the crash report (T17).
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_cast(_msg, state), do: {:noreply, state}

  # A catch-all stops with a fixed atom: format_status/1 cannot hide function_clause arguments.
  @impl true
  def handle_call(_msg, _from, state), do: {:stop, :unexpected_call, state}

  @impl true
  def terminate(_reason, %{client: client, client_mod: mod}) when is_pid(client) do
    mod.disconnect(client)
    :ok
  catch
    _kind, _reason -> :ok
  end

  def terminate(_reason, _state), do: :ok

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
      connection: s.connection,
      attempt: s.attempt,
      dropping: s.dropping,
      received: s.received,
      dropped: s.dropped,
      queue_max: s.queue_max
    }
  end

  defp format_state(_other), do: :redacted

  defp format_message({:publish, %{topic: t, payload: p}}) when is_binary(t) and is_binary(p),
    do: {:publish, %{topic_bytes: byte_size(t), payload_bytes: byte_size(p)}}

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

  # --- ingest -------------------------------------------------------------------

  defp ingest(msg, state) do
    {:message_queue_len, queue} = Process.info(self(), :message_queue_len)
    state = update_dropping(state, queue)

    cond do
      state.dropping -> drop(state, :queue_full)
      byte_size(msg.topic) > state.max_topic_bytes -> drop(state, :topic_too_long)
      Topic.validate_topic(msg.topic) != :ok -> drop(state, :topic_invalid)
      true -> store(msg, state)
    end
  end

  # Drop from a queue above the limit until it is shorter than half of the limit.
  defp update_dropping(%{dropping: false, queue_max: max} = state, queue) when queue > max,
    do: %{state | dropping: true}

  defp update_dropping(%{dropping: true, queue_max: max} = state, queue) when queue < div(max, 2),
    do: %{state | dropping: false}

  defp update_dropping(state, _queue), do: state

  defp store(msg, state) do
    put = %{
      topic: msg.topic,
      payload: msg.payload,
      retain: Map.get(msg, :retain) == true,
      qos: qos(Map.get(msg, :qos))
    }

    case put(state.store, put) do
      {:ok, seq} ->
        state.dispatcher.push(msg.topic, seq)
        state

      {:dropped, _reason} ->
        # The Store counts its own drops.
        %{state | dropped: state.dropped + 1}

      {:error, reason} ->
        drop(state, reason)
    end
  end

  # Only the reason atom of an exit leaves this function: the exit term has the message.
  defp put(store, put) do
    store.put(put)
  catch
    :exit, {:timeout, _call} -> {:error, :store_timeout}
    :exit, _other -> {:error, :store_down}
  end

  defp qos(qos) when qos in 0..2, do: qos
  defp qos(_other), do: 0

  defp drop(state, reason) do
    :telemetry.execute(@dropped, %{count: 1}, %{reason: reason})
    %{state | dropped: state.dropped + 1}
  end

  # --- connection ------------------------------------------------------------------

  defp connect(%{client_mod: mod} = state) do
    with {:ok, opts} <- connect_opts(state),
         {:ok, client} <- mod.connect(opts) do
      subscribe(%{state | client: client})
    else
      {:error, reason} -> failed(state, exit_reason(reason), nil)
    end
  end

  defp subscribe(%{client_mod: mod, client: client, broker: broker} = state) do
    roots = broker.subscribe_roots

    case mod.subscribe(client, Enum.map(roots, &{&1, 0})) do
      {:ok, codes} when is_list(codes) ->
        denied = for {root, code} <- Enum.zip(roots, codes), denied?(code), do: {root, code}
        Enum.each(denied, &log_denied/1)

        if roots != [] and length(denied) == length(roots) do
          mod.disconnect(client)
          failed(%{state | client: nil}, :subscribe_denied, nil)
        else
          up(state, denied != [])
        end

      {:error, reason} ->
        mod.disconnect(client)
        failed(%{state | client: nil}, exit_reason(reason), nil)
    end
  end

  defp denied?(code), do: is_integer(code) and code >= 0x80

  defp up(state, partly_refused) do
    log(:info, "broker_connected", event: :broker_connected)
    :telemetry.execute(@connection, %{count: 1}, %{state: :up})
    ref = make_ref()
    Process.send_after(self(), {:stable, ref}, @stable_ms)
    set_status(state, :connected, partly_refused)
    %{state | connection: :up, stable_ref: ref}
  end

  # The client was up (or is half up) and is lost.
  defp lost(state, reason, reason_code) do
    failed(%{state | client: nil}, reason, reason_code)
  end

  defp failed(state, reason, reason_code) do
    log_disconnected(reason, reason_code)

    if state.connection == :up do
      :telemetry.execute(@connection, %{count: 1}, %{state: :down})
    end

    status = if reason == :subscribe_denied, do: :refused, else: :not_connected
    set_status(state, status, false)
    Process.send_after(self(), :reconnect, backoff(state.attempt))
    %{state | client: nil, connection: :down, stable_ref: nil, attempt: state.attempt + 1}
  end

  # The table has the new values before the message goes out. One insert writes both rows, so
  # no reader sees a new state with an old value. Only a change of the state sends a message.
  defp set_status(%{readable: true}, status, partly_refused) do
    changed? = status != status()
    :ets.insert(@status_table, [{:partly_refused, partly_refused}, {:status, status}])
    if changed?, do: broadcast_status(status)
  end

  defp set_status(_state, _status, _partly_refused), do: :ok

  # A broadcast raises while PubSub restarts. The Broker must continue: the readers also read
  # the state from time to time.
  defp broadcast_status(status) do
    Phoenix.PubSub.broadcast(MqttLens.PubSub, @status_topic, {:broker_status, status})
  catch
    _kind, _reason -> :ok
  end

  defp log_disconnected(reason, nil) do
    log(:warning, "broker_disconnected reason=#{reason}",
      event: :broker_disconnected,
      reason: reason
    )
  end

  defp log_disconnected(reason, reason_code) do
    log(:warning, "broker_disconnected reason=#{reason} reason_code=#{reason_code}",
      event: :broker_disconnected,
      reason: reason,
      reason_code: reason_code
    )
  end

  # The metadata keys are for log handlers; the console format does not print them.
  defp log(level, message, metadata) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.log(level, message, metadata)
  end

  defp log_denied({root, code}) do
    log(:warning, "broker_subscribe_denied root=#{root} reason_code=#{code}",
      event: :broker_subscribe_denied,
      reason_code: code
    )
  end

  # --- connect options -----------------------------------------------------------------

  defp connect_opts(%{broker: broker, max_packet_bytes: max_packet}) do
    base = [
      host: String.to_charlist(broker.host),
      port: broker.port,
      clientid: broker.client_id,
      proto_ver: proto_ver(broker.protocol_version),
      clean_start: true,
      connect_timeout: @connect_timeout_s,
      properties: %{"Maximum-Packet-Size": max_packet}
    ]

    with {:ok, tls} <- tls_opts(broker) do
      {:ok, base ++ credentials(broker) ++ tls}
    end
  end

  defp proto_ver("3.1.1"), do: :v4
  defp proto_ver(_five), do: :v5

  defp credentials(%{anonymous: true}), do: []
  defp credentials(%{username: user, password: pw}), do: [username: user, password: pw]

  defp tls_opts(%{tls: true} = broker) do
    with {:ok, cacerts} <- cacerts(broker.ca_file) do
      {:ok,
       [
         ssl: true,
         ssl_opts: [
           versions: [:"tlsv1.3", :"tlsv1.2"],
           verify: :verify_peer,
           server_name_indication: String.to_charlist(broker.host),
           customize_hostname_check: [
             match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
           ],
           cacerts: cacerts,
           ciphers: ciphers()
         ]
       ]}
    end
  end

  defp tls_opts(_plain), do: {:ok, []}

  # Without a :ciphers key emqtt offers ssl:cipher_suites(all, V), which for
  # TLS 1.2 includes RC4, DES and 3DES. Give only the OTP default suites.
  defp ciphers do
    :ssl.cipher_suites(:default, :"tlsv1.3") ++ :ssl.cipher_suites(:default, :"tlsv1.2")
  end

  defp cacerts(nil) do
    {:ok, :public_key.cacerts_get()}
  rescue
    _ -> {:error, :tls_error}
  end

  defp cacerts(path) do
    with {:ok, pem} <- Files.read(path),
         [_ | _] = ders <- pem_certs(pem) do
      {:ok, ders}
    else
      _ -> {:error, :tls_error}
    end
  end

  defp pem_certs(pem) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der
  end

  # --- reduced reasons (T17) --------------------------------------------------------------

  # MQTT reason code of a DISCONNECT to a fixed atom.
  defp code_reason(0), do: :normal
  defp code_reason(code) when code in [0x86, 0x87], do: :not_authorized
  defp code_reason(0x95), do: :frame_too_large
  defp code_reason(_code), do: :other

  # The exit reason of a client or an error of connect/subscribe to a fixed atom. Only the
  # shape is looked at; no part of the term is kept.
  defp exit_reason(:normal), do: :normal
  defp exit_reason(:closed), do: :closed
  defp exit_reason(:tcp_closed), do: :closed
  defp exit_reason(:timeout), do: :timeout
  defp exit_reason(:econnrefused), do: :econnrefused
  defp exit_reason(:nxdomain), do: :nxdomain
  defp exit_reason(:tls_error), do: :tls_error
  defp exit_reason(:frame_too_large), do: :frame_too_large
  defp exit_reason(:frame_parse_error), do: :frame_parse_error
  defp exit_reason({:frame_parse_error, :frame_too_large}), do: :frame_too_large
  defp exit_reason(:not_authorized), do: :not_authorized
  defp exit_reason(:unauthorized_client), do: :not_authorized
  defp exit_reason(:bad_username_or_password), do: :not_authorized
  defp exit_reason(:subscribe_denied), do: :subscribe_denied
  defp exit_reason({:shutdown, inner}), do: exit_reason(inner)
  defp exit_reason({:tls_alert, _}), do: :tls_error
  defp exit_reason({:ssl_error, _}), do: :tls_error
  defp exit_reason({:timeout, _}), do: :timeout
  defp exit_reason({:frame_too_large, _}), do: :frame_too_large
  defp exit_reason({:frame_parse_error, _}), do: :frame_parse_error
  defp exit_reason({:disconnected, code, _props}) when is_integer(code), do: code_reason(code)
  defp exit_reason({:unauthorized_client, _}), do: :not_authorized
  defp exit_reason({:not_authorized, _}), do: :not_authorized
  defp exit_reason(_other), do: :other
end
