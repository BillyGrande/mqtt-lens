defmodule MqttLens.FakePublishClient do
  @moduledoc """
  A fake MQTT client for the send connection (ml-orl.5). It has the two callbacks of the
  behaviour `MqttLens.Publisher.Client`:

    * `connect(opts :: keyword()) :: {:ok, pid()} | {:error, term()}`
    * `publish(client :: pid(), topic :: binary(), payload :: binary(), properties :: map()) ::
      :ok | {:error, term()}`

  It does what emqtt 1.16.2 does (`deps/emqtt/src/emqtt.erl`):

    * The client process is linked to its owner (the option `:owner`, else the caller of
      `connect/1`) and it traps exits. Thus an exit signal of the owner does not stop a client
      that hangs. Only `:kill` stops it.
    * A connect that fails gives `{:error, reason}`, and the linked process stops with
      `{:shutdown, reason}`. So the owner also gets an exit signal.
    * `publish/4` (`emqtt:publish_via/3`) has no time limit. It waits for the answer or for the
      end of the client process. When the client stops, `publish/4` exits with the reason of the
      client, also with `:noproc` for a client that is not alive.
    * After an answer `{:error, reason}` for a message with QoS 0, the client stops with
      `{:shutdown, reason}`.

  The client process is a plain process: its exit makes no crash report. A control process
  (`start_supervised!({FakePublishClient, test_pid: self()})`) holds the settings. All clients
  stop when it stops. The test process gets:

    * `{:fake_publish, :connect, client | nil, opts}` for each connect (`nil`: it failed),
    * `{:fake_publish, :connect_waits, caller}` when a connect waits for `release_connect/1`,
    * `{:fake_publish, :publish, client, call}` when `publish/4` starts. `call` is a map with
      `:topic`, `:payload`, `:properties`, `:from` and `:at` (monotonic ms).
  """

  use Agent

  @control __MODULE__.Control

  @type answer ::
          :ok
          | {:delay, non_neg_integer()}
          | {:answer, term()}
          | {:error, term()}
          | {:exit, term()}
          | {:raise, Exception.t()}
          | {:throw, term()}
          | :hang

  # --- control ----------------------------------------------------------------------------

  @doc "Start the control process. `:test_pid` gets the messages."
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts) do
    state = %{test_pid: Keyword.fetch!(opts, :test_pid), connects: [], answer: :ok}
    Agent.start_link(fn -> state end, name: @control)
  end

  @doc """
  Append results for the next connects: `:ok`, `{:error, reason}` or `:wait` (the connect waits
  for `release_connect/1`, then it succeeds). With an empty list a connect succeeds.
  """
  @spec push_connects([:ok | :wait | {:error, term()}]) :: :ok
  def push_connects(results) when is_list(results),
    do: Agent.update(@control, &%{&1 | connects: &1.connects ++ results})

  @doc "Let the connect of `caller` continue."
  @spec release_connect(pid()) :: :ok
  def release_connect(caller) do
    send(caller, {__MODULE__, :release})
    :ok
  end

  @doc """
  Set what each later `publish/4` does:

    * `:ok`: the client answers `:ok`. `{:delay, ms}`: the same after `ms`.
    * `{:answer, term}`: the client answers `term` and stays alive.
    * `{:error, reason}`: the client answers `{:error, reason}` and stops.
    * `{:exit, reason}`: the client stops with `reason` and gives no answer.
    * `{:raise, exception}` and `{:throw, term}`: `publish/4` raises or throws after its call.
    * `:hang`: the client gives no answer and handles no message.
  """
  @spec set_answer(answer()) :: :ok
  def set_answer(answer), do: Agent.update(@control, &%{&1 | answer: answer})

  @doc "The client handles no message from now on. Only `:kill` stops it."
  @spec hang(pid()) :: :ok
  def hang(client) do
    send(client, :hang)
    :ok
  end

  @doc "The owner gets `message` from the client."
  @spec deliver(pid(), term()) :: :ok
  def deliver(client, message) do
    send(client, {:deliver, message})
    :ok
  end

  @doc "A DISCONNECT of the broker: the owner gets the message, then the client stops."
  @spec server_disconnect(pid(), non_neg_integer(), map()) :: :ok
  def server_disconnect(client, code, properties \\ %{}) do
    send(client, {:server_disconnect, code, properties})
    :ok
  end

  @doc "The client stops with `reason`."
  @spec exit_client(pid(), term()) :: :ok
  def exit_client(client, reason) do
    send(client, {:stop, reason})
    :ok
  end

  # --- behaviour --------------------------------------------------------------------------

  @doc false
  def connect(opts) when is_list(opts) do
    {test_pid, result} =
      Agent.get_and_update(@control, fn
        %{connects: [next | rest]} = s -> {{s.test_pid, next}, %{s | connects: rest}}
        s -> {{s.test_pid, :ok}, s}
      end)

    connect(result, test_pid, opts)
  end

  defp connect(:wait, test_pid, opts) do
    send(test_pid, {:fake_publish, :connect_waits, self()})

    receive do
      {__MODULE__, :release} -> connect(:ok, test_pid, opts)
    end
  end

  defp connect(:ok, test_pid, opts) do
    owner = Keyword.get(opts, :owner, self())
    caller = self()
    ref = make_ref()

    client =
      spawn_link(fn ->
        Process.flag(:trap_exit, true)
        control = Process.monitor(@control)
        if owner != caller, do: Process.link(owner)
        send(caller, {ref, :up})
        loop(%{owner: owner, control: control})
      end)

    receive do
      {^ref, :up} -> :ok
    end

    send(test_pid, {:fake_publish, :connect, client, opts})
    {:ok, client}
  end

  defp connect({:error, reason}, test_pid, opts) do
    client = spawn_link(fn -> exit({:shutdown, reason}) end)
    ref = Process.monitor(client)

    receive do
      {:DOWN, ^ref, :process, ^client, _reason} -> :ok
    end

    send(test_pid, {:fake_publish, :connect, nil, opts})
    {:error, reason}
  end

  @doc false
  def publish(client, topic, payload, properties)
      when is_pid(client) and is_binary(topic) and is_binary(payload) and is_map(properties) do
    %{test_pid: test_pid, answer: answer} = Agent.get(@control, & &1)

    call = %{
      topic: topic,
      payload: payload,
      properties: properties,
      from: self(),
      at: System.monotonic_time(:millisecond)
    }

    send(test_pid, {:fake_publish, :publish, client, call})
    ref = Process.monitor(client)
    send(client, {:publish, self(), ref, answer})

    receive do
      {^ref, {:raise, exception}} -> raise exception
      {^ref, {:throw, term}} -> throw(term)
      {^ref, {:answer, term}} -> demonitor(ref, term)
      {:DOWN, ^ref, :process, ^client, reason} -> exit(reason)
    end
  end

  defp demonitor(ref, term) do
    Process.demonitor(ref, [:flush])
    term
  end

  # --- client process ---------------------------------------------------------------------

  defp loop(%{owner: owner, control: control} = state) do
    receive do
      {:publish, from, ref, answer} ->
        answer(answer, from, ref, state)
        loop(state)

      :hang ->
        hang_until_end(state)

      {:deliver, message} ->
        send(owner, message)
        loop(state)

      {:server_disconnect, code, properties} ->
        send(owner, {:disconnected, code, properties})
        exit({:shutdown, {:disconnected, code, properties}})

      {:stop, reason} ->
        exit(reason)

      {:EXIT, ^owner, reason} ->
        exit({:shutdown, {:owner, owner, reason}})

      {:DOWN, ^control, :process, _pid, _reason} ->
        exit(:normal)
    end
  end

  defp answer(:ok, from, ref, _state), do: send(from, {ref, {:answer, :ok}})

  defp answer({:delay, ms}, from, ref, _state) do
    Process.sleep(ms)
    send(from, {ref, {:answer, :ok}})
  end

  defp answer({:error, reason}, from, ref, _state) do
    send(from, {ref, {:answer, {:error, reason}}})
    exit({:shutdown, reason})
  end

  defp answer({:exit, reason}, _from, _ref, _state), do: exit(reason)
  defp answer(:hang, _from, _ref, state), do: hang_until_end(state)
  defp answer(other, from, ref, _state), do: send(from, {ref, other})

  defp hang_until_end(%{control: control}) do
    receive do
      {:DOWN, ^control, :process, _pid, _reason} -> exit(:normal)
    end
  end
end
