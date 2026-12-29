defmodule MqttLens.TestAuditDevice do
  @moduledoc """
  A replacement for standard output in the tests of `MqttLens.Audit` (ml-orl.4).

  It is a process that speaks the Erlang I/O protocol, as `:user` does. It records each write
  request. The mode says how it answers:

    * `:ok` - it accepts each write at once.
    * `{:delay, ms}` - it accepts one write after the other, each one after `ms`.
    * `{:error, reason}` - it answers each write with this error.
    * `:stuck` - it gives no answer. It holds the requests until `release/1` or `answer/2`.

  For a closed standard output, use the pid of a stopped device.
  """
  use GenServer

  @type mode :: :ok | :stuck | {:delay, pos_integer()} | {:error, term()}

  @doc "Start a device that is not linked to the caller."
  @spec start(mode()) :: pid()
  def start(mode \\ :ok) do
    {:ok, pid} = GenServer.start(__MODULE__, mode)
    pid
  end

  def child_spec(mode), do: %{id: make_ref(), start: {GenServer, :start_link, [__MODULE__, mode]}}

  @doc "Change the mode for the next requests. The held requests stay."
  def set_mode(device, mode), do: GenServer.call(device, {:mode, mode})

  @doc "Accept all held requests, in their order, and each later request."
  def release(device), do: GenServer.call(device, :release)

  @doc "Answer the oldest held request. Does nothing when there is none."
  def answer(device, reply), do: GenServer.call(device, {:answer, reply})

  @doc "The bytes of each write request, also of a refused and a held one, oldest first."
  @spec writes(pid()) :: [binary()]
  def writes(device), do: device |> timed_writes() |> Enum.map(&elem(&1, 1))

  @doc "As `writes/1`, with the monotonic time in ms of each request."
  @spec timed_writes(pid()) :: [{integer(), binary()}]
  def timed_writes(device), do: GenServer.call(device, :writes)

  @impl true
  def init(mode), do: {:ok, %{mode: mode, writes: [], held: :queue.new()}}

  @impl true
  def handle_call({:mode, mode}, _from, state), do: {:reply, :ok, %{state | mode: mode}}
  def handle_call(:writes, _from, state), do: {:reply, Enum.reverse(state.writes), state}

  def handle_call(:release, _from, state) do
    for request <- :queue.to_list(state.held), do: reply(request, :ok)
    {:reply, :ok, %{state | mode: :ok, held: :queue.new()}}
  end

  def handle_call({:answer, answer}, _from, state) do
    case :queue.out(state.held) do
      {{:value, request}, held} ->
        reply(request, answer)
        {:reply, :ok, %{state | held: held}}

      {:empty, _held} ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:io_request, from, ref, request}, state) do
    case bytes(request) do
      {:ok, data} ->
        writes = [{System.monotonic_time(:millisecond), data} | state.writes]
        {:noreply, handle_write({from, ref}, %{state | writes: writes})}

      :error ->
        reply({from, ref}, {:error, :request})
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp handle_write(request, %{mode: :stuck} = state),
    do: %{state | held: :queue.in(request, state.held)}

  defp handle_write(request, %{mode: {:delay, ms}} = state) do
    Process.sleep(ms)
    reply(request, :ok)
    state
  end

  defp handle_write(request, %{mode: answer} = state) do
    reply(request, answer)
    state
  end

  defp reply({from, ref}, answer), do: send(from, {:io_reply, ref, answer})

  defp bytes({:put_chars, encoding, module, function, args}),
    do: bytes({:put_chars, encoding, apply(module, function, args)})

  defp bytes({:put_chars, :unicode, chars}), do: binary(chars, :utf8)
  defp bytes({:put_chars, :latin1, chars}), do: binary(chars, :latin1)
  defp bytes(_other), do: :error

  defp binary(chars, encoding) do
    case :unicode.characters_to_binary(chars, encoding, encoding) do
      data when is_binary(data) -> {:ok, data}
      _error -> :error
    end
  end
end
