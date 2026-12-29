defmodule MqttLens.Publisher do
  @moduledoc """
  The send connection: a second MQTT connection that only sends.

  It starts only with `publish.enabled = true`. It connects at its start, never subscribes,
  drops each message that it receives and reconnects with the backoff of the
  `MqttLens.Broker`. It has no send queue: it handles one request at a time.

  `publish/4` gives one of three results:

    * `:sent`: the MQTT client answered `:ok`.
    * `{:refused, reason}`: no call of the MQTT client started. The reason is `:not_connected`,
      `:expired`, `:topic_not_allowed` or `:check_failed`.
    * `:unknown`: the message is possibly on the network. It is each result that is not `:ok`
      after the call started, and each end or silence of this process after it got the request.
      Nothing is sent again.

  The call of the client runs in a helper process, because the MQTT library sets no time limit.
  A client that gives no answer in `:client_timeout`, or an answer that is not `:ok`, is killed
  and a new connection starts. A guard process also kills the client when this process ends.

  Options of `start_link/1`: `:publish` (the map of `MqttLens.Config.Publish`), `:broker` (the
  map of `MqttLens.Config.Broker`), `:client` (default the emqtt adapter), `:client_timeout`
  (3 000 ms), `:backoff` (from the attempt to ms) and `:stable_ms` (60 000 ms).

  No topic, payload, user or password goes into a log or into the state shown by
  `format_status/1`.

  Spec: features/publish.md (P3.1 to P3.13, P4.4, P4.5, P4.12).
  """

  use GenServer

  require Logger

  alias MqttLens.Authz.Topic
  alias MqttLens.Broker.Connection
  alias MqttLens.CrashReason

  @deadline_ms 2_000
  @client_timeout_ms 3_000
  @caller_timeout_ms 6_000
  @stable_ms 60_000
  @connect_timeout_s 10
  # MQTT 5: the largest packet that the broker can send to this connection. It gets only
  # acknowledgements and a DISCONNECT.
  @max_packet_bytes 65_536
  @expiry_s 5
  # P3.11: old data must not stay in the socket for a long time.
  @tcp_opts [
    send_timeout: 2_000,
    send_timeout_close: true,
    user_timeout: 5_000,
    linger: {true, 0}
  ]

  @status_table __MODULE__

  defstruct [
    :publish,
    :broker,
    :client_mod,
    :client_timeout,
    :backoff,
    :stable_ms,
    client: nil,
    connection: :down,
    attempt: 0,
    stable_ref: nil
  ]

  @type refusal :: :not_connected | :expired | :topic_not_allowed | :check_failed
  @type result :: :sent | :unknown | {:refused, refusal()}

  @doc "Start the send connection. See the moduledoc for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The deadline of a send that is confirmed now (P3.9): a monotonic time in ms."
  @spec new_deadline() :: integer()
  def new_deadline, do: now() + @deadline_ms

  @doc "The state of the connection. It never waits for the process."
  @spec status() :: :connected | :not_connected
  def status do
    case :ets.lookup(@status_table, :status) do
      [{:status, status}] -> status
      [] -> :not_connected
    end
  rescue
    ArgumentError -> :not_connected
  end

  @doc """
  Send `payload` to `topic`, but not after `deadline`. It never raises or exits. The option
  `:timeout` is the time that the caller waits for the result (6 000 ms).
  """
  @spec publish(term(), term(), term(), keyword()) :: result()
  def publish(topic, payload, deadline, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @caller_timeout_ms)

    # With no connection the request does not go to the process, which can be in a connect.
    case {Process.whereis(__MODULE__), status()} do
      {pid, :connected} when is_pid(pid) ->
        request(pid, {:publish, topic, payload, deadline}, timeout)

      _ ->
        {:refused, :not_connected}
    end
  catch
    _kind, _reason -> {:refused, :check_failed}
  end

  # After the request went out, the caller cannot know if the send started.
  defp request(pid, request, timeout) do
    GenServer.call(pid, request, timeout)
  catch
    _kind, _reason -> :unknown
  end

  # --- callbacks ------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:message_queue_data, :off_heap)

    state = %__MODULE__{
      publish: Keyword.fetch!(opts, :publish),
      broker: Keyword.fetch!(opts, :broker),
      client_mod: Keyword.get(opts, :client, MqttLens.Publisher.Client.Emqtt),
      client_timeout: Keyword.get(opts, :client_timeout, @client_timeout_ms),
      backoff: Keyword.get(opts, :backoff, &MqttLens.Broker.backoff/1),
      stable_ms: Keyword.get(opts, :stable_ms, @stable_ms)
    }

    :ets.new(@status_table, [:named_table, :protected, read_concurrency: true])
    set_status(:not_connected)

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_call({:publish, topic, payload, deadline}, _from, %__MODULE__{} = state) do
    case check(state, topic, payload, deadline) do
      :ok ->
        {result, state} = send_message(state, topic, payload)
        {:reply, result, state}

      {:refused, _reason} = refused ->
        {:reply, refused, state}
    end
  end

  # A stop with a fixed atom: format_status/1 cannot hide function_clause arguments.
  def handle_call(_msg, _from, state), do: {:stop, :unexpected_call, state}

  @impl true
  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  def handle_info({:disconnected, code, _properties}, %{client: client} = state)
      when is_pid(client) and is_integer(code) do
    {:noreply, drop_client(state, Connection.code_reason(code))}
  end

  def handle_info({:EXIT, pid, reason}, %{client: pid} = state) when is_pid(pid) do
    {:noreply, failed(state, Connection.exit_reason(reason))}
  end

  def handle_info(:reconnect, %{client: nil} = state), do: {:noreply, connect(state)}

  def handle_info({:stable, ref}, %{stable_ref: ref} = state) when is_reference(ref),
    do: {:noreply, %{state | attempt: 0, stable_ref: nil}}

  # This also drops each message that the connection receives (P3.5).
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{client: client}) when is_pid(client), do: Process.exit(client, :kill)
  def terminate(_reason, _state), do: :ok

  @impl true
  def format_status(status) do
    status
    |> Map.update(:state, :redacted, &format_state/1)
    |> Map.update(:message, :redacted, fn _message -> :redacted end)
    |> Map.update(:reason, :redacted, &CrashReason.format/1)
    |> Map.put(:log, [])
  end

  defp format_state(%__MODULE__{} = s), do: %{connection: s.connection, attempt: s.attempt}
  defp format_state(_other), do: :redacted

  # --- send -------------------------------------------------------------------

  # The checks before the call of the client. The deadline is the last one.
  defp check(state, topic, payload, deadline) do
    cond do
      state.client == nil -> {:refused, :not_connected}
      # In the term order an integer is less than each atom: nil would never be over.
      not (is_binary(topic) and is_binary(payload) and is_integer(deadline)) -> refused_value()
      not allowed?(state.publish.allowed_topics, topic) -> {:refused, :topic_not_allowed}
      now() > deadline -> {:refused, :expired}
      true -> :ok
    end
  end

  defp refused_value, do: {:refused, :check_failed}

  # P4.12. A filter as text is not a topic name, also when it is equal to an entry.
  defp allowed?(filters, topic) do
    Topic.validate_topic(topic) == :ok and Enum.any?(filters, &Topic.matches?(&1, topic))
  end

  # From here on each result that is not :ok is :unknown (P3.10).
  defp send_message(%{client_mod: mod, client: client} = state, topic, payload) do
    properties = properties(state.broker)

    {helper, ref} =
      spawn_monitor(fn -> exit({:shutdown, call(mod, client, topic, payload, properties)}) end)

    receive do
      {:DOWN, ^ref, :process, ^helper, {:shutdown, :sent}} ->
        {:sent, state}

      {:DOWN, ^ref, :process, ^helper, reason} ->
        {:unknown, drop_client(state, Connection.exit_reason(reason))}
    after
      state.client_timeout ->
        state = drop_client(state, :timeout)
        Process.exit(helper, :kill)
        Process.demonitor(ref, [:flush])
        {:unknown, state}
    end
  end

  # Only a fixed atom leaves the helper: an error term can hold the message.
  defp call(mod, client, topic, payload, properties) do
    case mod.publish(client, topic, payload, properties) do
      :ok -> :sent
      {:error, reason} -> Connection.exit_reason(reason)
      _other -> :other
    end
  catch
    :exit, reason -> Connection.exit_reason(reason)
    _kind, _reason -> :other
  end

  # P3.12: MQTT 3.1.1 has no expiry.
  defp properties(%{protocol_version: "3.1.1"}), do: %{}
  defp properties(_five), do: %{"Message-Expiry-Interval": @expiry_s}

  # --- connection ---------------------------------------------------------------

  defp connect(state) do
    case open(state) do
      {:ok, client} ->
        guard(client)
        up(%{state | client: client})

      {:error, reason} ->
        failed(state, Connection.exit_reason(reason))
    end
  end

  defp open(%{client_mod: mod} = state) do
    with {:ok, opts} <- connect_opts(state), do: mod.connect(opts)
  catch
    _kind, reason -> {:error, reason}
  end

  # A client that hangs in a send does not see the end of its owner. This also covers a kill of
  # this process, where terminate/2 does not run.
  defp guard(client) do
    owner = self()

    spawn(fn ->
      owner_ref = Process.monitor(owner)
      client_ref = Process.monitor(client)

      receive do
        {:DOWN, ^owner_ref, :process, _pid, _reason} -> Process.exit(client, :kill)
        {:DOWN, ^client_ref, :process, _pid, _reason} -> :ok
      end
    end)
  end

  defp up(state) do
    ref = make_ref()
    Process.send_after(self(), {:stable, ref}, state.stable_ms)
    log(:info, "publish_connected", event: :publish_connected)
    set_status(:connected)
    %{state | connection: :up, stable_ref: ref}
  end

  # Kill, not a stop call: a client that hangs does not answer (P3.9). Its exit message then
  # matches no client and has no effect.
  defp drop_client(%{client: client} = state, reason) do
    Process.exit(client, :kill)
    failed(state, reason)
  end

  defp failed(state, reason) do
    set_status(:not_connected)

    log(:warning, "publish_disconnected reason=#{reason}",
      event: :publish_disconnected,
      reason: reason
    )

    Process.send_after(self(), :reconnect, state.backoff.(state.attempt))
    %{state | client: nil, connection: :down, stable_ref: nil, attempt: state.attempt + 1}
  end

  defp set_status(status), do: :ets.insert(@status_table, {:status, status})

  # The metadata keys are for log handlers; the console format does not print them.
  defp log(level, message, metadata) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.log(level, message, metadata)
  end

  defp connect_opts(%{broker: broker, publish: publish}) do
    base = [
      host: String.to_charlist(broker.host),
      port: broker.port,
      clientid: publish.client_id,
      proto_ver: proto_ver(broker.protocol_version),
      clean_start: true,
      connect_timeout: @connect_timeout_s,
      properties: %{"Maximum-Packet-Size": @max_packet_bytes},
      tcp_opts: @tcp_opts
    ]

    with {:ok, tls} <- Connection.tls_opts(broker) do
      {:ok, base ++ credentials(publish) ++ tls}
    end
  end

  defp proto_ver("3.1.1"), do: :v4
  defp proto_ver(_five), do: :v5

  defp credentials(%{anonymous: true}), do: []
  defp credentials(%{username: user, password: pw}), do: [username: user, password: pw]

  defp now, do: System.monotonic_time(:millisecond)
end
