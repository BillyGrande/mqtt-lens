defmodule MqttLens.FakeMqttClient do
  @moduledoc """
  A fake MQTT client for the `MqttLens.Broker` tests (ml-mna.5).

  It implements the `MqttLens.Broker.Client` behaviour with the same message
  contract as emqtt 1.16.2 with no `msg_handler`:

    * `connect/1` starts one client process, linked to the caller (the
      `Broker`), as `emqtt:start_link/1` does. The client process sends
      `{:publish, msg}` to the caller. `msg` is a map with the emqtt keys
      (`qos`, `dup`, `retain`, `packet_id`, `topic`, `properties`, `payload`,
      `via`, `client_pid`).
    * The topic and the payload of each message are sub-binaries of one fresh
      packet binary, as `emqtt_frame` makes them.
    * A broker DISCONNECT gives `{:disconnected, reason_code, properties}` to
      the caller, and then the client process exits with
      `{:shutdown, {:disconnected, reason_code, properties}}`.
    * Other exits (`exit_client/2`) give only the exit signal.
    * `disconnect/1` stops the client process with the reason `:normal`.

  The client process is a plain process, not a `gen_server`. Thus its exit
  makes no crash report, and a log test sees only the logs of the `Broker`.

  The test controls the fake with a control process (started with
  `start_supervised!({MqttLens.FakeMqttClient, test_pid: self()})`). The fake
  sends these messages to the test process:

    * `{:fake_mqtt, :connect, client_pid | nil, opts}` for each connect
      attempt (`nil` when the attempt fails),
    * `{:fake_mqtt, :subscribe, client_pid, topics}` for each subscribe call,
    * `{:fake_mqtt, :disconnect, client_pid}` for each disconnect call.

  Callbacks:

    * `connect(opts :: keyword()) :: {:ok, pid()} | {:error, term()}`
    * `subscribe(client :: pid(), [{root :: binary(), qos :: 0}]) ::
      {:ok, [reason_code :: non_neg_integer()]} | {:error, term()}` with one
      reason code for each topic, in the same order (SUBACK).
    * `disconnect(client :: pid()) :: :ok`
  """

  @behaviour MqttLens.Broker.Client

  use Agent

  @control __MODULE__.Control

  # --- control --------------------------------------------------------------

  @doc """
  Start the control process. Options:

    * `:test_pid` (required): the process that gets the `{:fake_mqtt, ...}` messages.
    * `:connect_results`: a list of results for the next connect attempts, each
      `:ok` or `{:error, reason}`. When the list is empty, a connect succeeds.
    * `:suback`: a map from a root to a SUBACK reason code (default 0).
  """
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts) do
    state = %{
      test_pid: Keyword.fetch!(opts, :test_pid),
      connect_results: Keyword.get(opts, :connect_results, []),
      suback: Keyword.get(opts, :suback, %{})
    }

    Agent.start_link(fn -> state end, name: @control)
  end

  @doc "Set the SUBACK reason codes for the next subscribe calls."
  @spec set_suback(%{optional(binary()) => non_neg_integer()}) :: :ok
  def set_suback(suback) when is_map(suback),
    do: Agent.update(@control, &Map.put(&1, :suback, suback))

  @doc "Append results for the next connect attempts."
  @spec push_connect_results([:ok | {:error, term()}]) :: :ok
  def push_connect_results(results) when is_list(results),
    do: Agent.update(@control, &Map.update!(&1, :connect_results, fn old -> old ++ results end))

  # --- behaviour --------------------------------------------------------------

  @impl true
  def connect(opts) when is_list(opts) do
    owner = self()

    {test_pid, result} =
      Agent.get_and_update(@control, fn
        %{connect_results: [next | rest]} = s ->
          {{s.test_pid, next}, %{s | connect_results: rest}}

        %{connect_results: []} = s ->
          {{s.test_pid, :ok}, s}
      end)

    case result do
      :ok ->
        client = spawn_link(fn -> loop(owner) end)
        send(test_pid, {:fake_mqtt, :connect, client, opts})
        {:ok, client}

      {:error, reason} ->
        send(test_pid, {:fake_mqtt, :connect, nil, opts})
        {:error, reason}
    end
  end

  @impl true
  def subscribe(client, topics) when is_pid(client) and is_list(topics) do
    %{test_pid: test_pid, suback: suback} = Agent.get(@control, & &1)
    send(test_pid, {:fake_mqtt, :subscribe, client, topics})

    if Process.alive?(client) do
      {:ok, Enum.map(topics, fn {root, _qos} -> Map.get(suback, root, 0) end)}
    else
      {:error, :closed}
    end
  end

  @impl true
  def disconnect(client) when is_pid(client) do
    %{test_pid: test_pid} = Agent.get(@control, & &1)
    send(test_pid, {:fake_mqtt, :disconnect, client})
    send(client, :stop)
    :ok
  end

  # --- test helpers -----------------------------------------------------------

  @doc """
  Make the client send one PUBLISH to its owner. Options: `:retain`
  (default `false`), `:qos` (default 0), `:properties` (default `%{}`).
  Returns after the message is sent.
  """
  @spec publish(pid(), binary(), binary() | non_neg_integer(), keyword()) :: :ok
  def publish(client, topic, payload, opts \\ []) do
    publish_many(client, 1, fn _i -> {topic, payload, opts} end)
  end

  @doc """
  Make the client send `count` PUBLISH messages to its owner. `fun.(i)` (i from
  1 to `count`) returns `{topic, payload}` or `{topic, payload, opts}`. The
  payload is a binary or a size in bytes (the client then makes the bytes).
  The client makes one fresh packet binary for each message, so no two
  messages share a binary. Returns after all messages are sent.
  """
  @spec publish_many(pid(), pos_integer(), (pos_integer() -> tuple())) :: :ok
  def publish_many(client, count, fun) when is_integer(count) and count > 0 do
    ref = make_ref()
    send(client, {:publish, self(), ref, count, fun})

    receive do
      {^ref, :ok} -> :ok
    after
      60_000 -> raise "fake MQTT client did not send the messages"
    end
  end

  @doc """
  Simulate a DISCONNECT from the broker: the owner gets
  `{:disconnected, reason_code, properties}`, then the client exits with
  `{:shutdown, {:disconnected, reason_code, properties}}` (emqtt 1.16.2).
  """
  @spec server_disconnect(pid(), non_neg_integer(), map()) :: :ok
  def server_disconnect(client, reason_code, properties \\ %{}) do
    send(client, {:server_disconnect, reason_code, properties})
    :ok
  end

  @doc "Make the client process exit with `reason` (for example a socket or parse error)."
  @spec exit_client(pid(), term()) :: :ok
  def exit_client(client, reason) do
    send(client, {:exit, reason})
    :ok
  end

  # --- client process ---------------------------------------------------------

  defp loop(owner) do
    receive do
      {:publish, from, ref, count, fun} ->
        Enum.each(1..count, fn i -> send(owner, {:publish, message(fun.(i))}) end)
        send(from, {ref, :ok})
        loop(owner)

      {:server_disconnect, reason_code, properties} ->
        send(owner, {:disconnected, reason_code, properties})
        exit({:shutdown, {:disconnected, reason_code, properties}})

      {:exit, reason} ->
        exit(reason)

      :stop ->
        exit(:normal)
    end
  end

  defp message({topic, payload}), do: message({topic, payload, []})

  defp message({topic, payload, opts}) when is_binary(topic) do
    payload_size = if is_integer(payload), do: payload, else: byte_size(payload)
    topic_size = byte_size(topic)

    # One fresh packet binary: fixed header byte, topic length, topic, payload.
    packet =
      if is_integer(payload) do
        fill = :binary.copy(<<?a + rem(System.unique_integer([:positive]), 26)>>, payload)
        <<0x30, topic_size::16, topic::binary, fill::binary>>
      else
        <<0x30, topic_size::16, topic::binary, payload::binary>>
      end

    %{
      qos: Keyword.get(opts, :qos, 0),
      dup: false,
      retain: Keyword.get(opts, :retain, false),
      packet_id: :undefined,
      topic: binary_part(packet, 3, topic_size),
      properties: Keyword.get(opts, :properties, %{}),
      payload: binary_part(packet, 3 + topic_size, payload_size),
      via: :default,
      client_pid: self()
    }
  end
end
