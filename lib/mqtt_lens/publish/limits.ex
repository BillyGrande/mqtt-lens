defmodule MqttLens.Publish.Limits do
  @moduledoc """
  The limits of sending: one bucket for each user and one for the full app.

  One process counts all of them, one event after the other. Thus events that come at the same
  time cannot go above a limit. A full bucket has 10 tokens. The amounts are integers, so a
  token comes back in exactly 60 000 / rate ms. An event that is limited takes no token. A
  bucket is removed only when it is full again. After a restart each bucket is full.

  Options of `start_link/1`: `:user_events_per_minute`, `:total_sends_per_minute`, `:clock`
  (a 0-arity function, monotonic ms) and `:sweep_interval_ms` (60 000 ms).

  Spec: features/publish.md, P5.2 to P5.4 and P5.6.
  """

  use GenServer

  @burst 10
  # One token. A bucket gets `rate` of these units in each ms.
  @token 60_000
  @full @burst * @token
  @timeout_ms 1_000
  @sweep_interval_ms 60_000

  @type result :: :ok | :limited | :no_answer

  @doc "Start the process. See the moduledoc for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Count one event of the user `sub`. It never raises or exits."
  @spec take_user(term(), timeout()) :: result()
  def take_user(sub, timeout \\ @timeout_ms), do: take({:user, sub}, timeout)

  @doc "Count one send of the full app. It never raises or exits."
  @spec take_total(timeout()) :: result()
  def take_total(timeout \\ @timeout_ms), do: take(:total, timeout)

  # P5.4: a process that does not run or does not answer gives no permission.
  defp take(key, timeout) do
    GenServer.call(__MODULE__, {:take, key}, timeout)
  catch
    :exit, _reason -> :no_answer
  end

  @impl true
  def init(opts) do
    state = %{
      rates: %{
        user: Keyword.fetch!(opts, :user_events_per_minute),
        total: Keyword.fetch!(opts, :total_sends_per_minute)
      },
      clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
      sweep_interval_ms: Keyword.get(opts, :sweep_interval_ms, @sweep_interval_ms),
      # key => {units, time of these units}. A key with no entry has a full bucket.
      buckets: %{}
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:take, key}, _from, state) do
    now = state.clock.()
    units = units(state, key, now)

    if units >= @token do
      {:reply, :ok, put_in(state.buckets[key], {units - @token, now})}
    else
      {:reply, :limited, state}
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    now = state.clock.()
    buckets = Map.reject(state.buckets, fn {key, _} -> units(state, key, now) == @full end)
    schedule(state)
    {:noreply, %{state | buckets: buckets}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp units(state, key, now) do
    case state.buckets do
      %{^key => {units, at}} -> min(@full, units + (now - at) * rate(state, key))
      _ -> @full
    end
  end

  defp rate(state, {:user, _sub}), do: state.rates.user
  defp rate(state, :total), do: state.rates.total

  defp schedule(state), do: Process.send_after(self(), :sweep, state.sweep_interval_ms)
end
