defmodule MqttLens.Broker.Client do
  @moduledoc """
  The MQTT client behaviour of `MqttLens.Broker`.

  The behaviour has three callbacks: `connect/1`, `subscribe/2` and `disconnect/1`. It has no
  callback that sends a message to the broker: the app never publishes (T19).

  `connect/1` starts a client process linked to the caller. The client process sends the caller
  `{:publish, msg}` and `{:disconnected, reason_code, properties}` messages (the emqtt contract
  with no message handler).

  Spec: features/broker-ingest.md ("Broker connection"), decisions/0004-emqtt-without-quic.md.
  """

  @doc "Start a client process and connect it. The connect options use the emqtt names."
  @callback connect(opts :: keyword()) :: {:ok, pid()} | {:error, term()}

  @doc "Subscribe to topic filters. Returns one reason code for each filter (SUBACK), in order."
  @callback subscribe(client :: pid(), topics :: [{binary(), 0}]) ::
              {:ok, [non_neg_integer()]} | {:error, term()}

  @doc "Close the connection and stop the client process."
  @callback disconnect(client :: pid()) :: :ok
end

defmodule MqttLens.Broker.Client.Emqtt do
  @moduledoc """
  The `emqtt` adapter of `MqttLens.Broker.Client`.

  The adapter gives the options to `emqtt` as they are, with no `reconnect` option: the
  `Broker` owns the reconnect and its backoff. TCP back pressure is not possible with this
  adapter: `emqtt` sets the socket to `{active, once}` again after each packet and sends each
  PUBLISH to the owner with no flow control. The `Broker` bounds its mailbox by dropping
  messages (see `MqttLens.Broker`).
  """

  @behaviour MqttLens.Broker.Client

  @impl true
  def connect(opts) when is_list(opts) do
    case :emqtt.start_link(Keyword.delete(opts, :reconnect)) do
      {:ok, pid} -> connect_client(pid)
      {:error, reason} -> {:error, reason}
      :ignore -> {:error, :ignore}
    end
  end

  defp connect_client(pid) do
    case :emqtt.connect(pid) do
      {:ok, _properties} ->
        {:ok, pid}

      {:error, reason} ->
        stop(pid)
        {:error, reason}
    end
  catch
    :exit, reason ->
      stop(pid)
      {:error, reason}
  end

  @impl true
  def subscribe(client, topics) when is_pid(client) and is_list(topics) do
    case :emqtt.subscribe(client, %{}, Enum.map(topics, fn {t, qos} -> {t, [qos: qos]} end)) do
      {:ok, _properties, codes} -> {:ok, codes}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  def disconnect(client) when is_pid(client) do
    _ = :emqtt.disconnect(client)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp stop(pid) do
    :emqtt.stop(pid)
  catch
    :exit, _reason -> :ok
  end
end
