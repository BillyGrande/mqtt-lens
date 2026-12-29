defmodule MqttLens.Publisher.Client do
  @moduledoc """
  The MQTT client behaviour of `MqttLens.Publisher`, the send connection.

  It has two callbacks: `connect/1` and `publish/4`. It has no callback to subscribe and none
  to disconnect: to end a client, the caller kills its process. The read connection has its own
  behaviour, `MqttLens.Broker.Client`, with no send function (T19).

  `connect/1` starts a client process linked to the caller. The client process sends the caller
  `{:publish, msg}` and `{:disconnected, reason_code, properties}` messages.

  Spec: features/publish.md, P3.5, P3.6, P3.9, P4.4 and P4.5.
  """

  @doc "Start a client process and connect it. The connect options use the emqtt names."
  @callback connect(opts :: keyword()) :: {:ok, pid()} | {:error, term()}

  @doc """
  Send one message with QoS 0 and retain `false`. It can wait with no limit, and it can exit:
  the caller sets the limit and catches the exit.
  """
  @callback publish(
              client :: pid(),
              topic :: binary(),
              payload :: binary(),
              properties :: map()
            ) :: :ok | {:error, term()}
end

defmodule MqttLens.Publisher.Client.Emqtt do
  @moduledoc """
  The `emqtt` adapter of `MqttLens.Publisher.Client`. It is the only module of the app that
  calls a send function of emqtt. It sets no `reconnect` option: the reconnect function of the
  library can send stored messages again (P3.7).
  """

  @behaviour MqttLens.Publisher.Client

  @impl true
  def connect(opts) when is_list(opts) do
    case :emqtt.start_link(Keyword.delete(opts, :reconnect)) do
      {:ok, pid} -> connect_client(pid)
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def publish(client, topic, payload, properties) do
    :emqtt.publish(client, topic, properties, payload, qos: 0, retain: false)
  end

  defp connect_client(pid) do
    case :emqtt.connect(pid) do
      {:ok, _properties} ->
        {:ok, pid}

      {:error, reason} ->
        kill(pid)
        {:error, reason}
    end
  catch
    :exit, reason ->
      kill(pid)
      {:error, reason}
  end

  # A stop call can hang as a send can. The unlink first: the kill then has no effect on the
  # caller.
  defp kill(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
  end
end
