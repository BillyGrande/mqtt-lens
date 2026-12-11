defmodule MqttLens.Auth.Flows do
  @moduledoc """
  Login flow store (ETS). One flow holds the OIDC state, nonce and PKCE
  verifier of one login. Each value is 256 bit from
  `:crypto.strong_rand_bytes/1`, as URL-safe Base64 text without padding
  (43 characters). The flow ID has the same form.

  `take/1` returns a flow one time and deletes it. The table is `:protected`
  and owned by this process.

  Start options (a missing option has the spec value): `:clock` (0-arity
  function, milliseconds), `:ttl_ms` (5 min), `:max_flows` (10 000),
  `:sweep_interval_ms` (60 000).
  """
  use GenServer

  @type flow :: %{state: binary(), nonce: binary(), pkce_verifier: binary()}

  # --- client ---------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Stores a new flow. `attrs` is an opaque map."
  @spec put(map()) :: {:ok, binary(), flow()} | {:error, :full}
  def put(attrs) when is_map(attrs) do
    flow = %{state: random(), nonce: random(), pkce_verifier: random()}
    id = random()

    with :ok <- GenServer.call(__MODULE__, {:put, id, flow}), do: {:ok, id, flow}
  end

  @doc "Returns the flow one time and deletes it."
  @spec take(term()) :: {:ok, flow()} | {:error, atom()}
  def take(id) when is_binary(id), do: GenServer.call(__MODULE__, {:take, id})
  def take(_), do: {:error, :invalid}

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  # --- server ---------------------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      flows: :ets.new(:mqtt_lens_flows, [:set, :protected]),
      clock: Keyword.get(opts, :clock, &__MODULE__.now/0),
      ttl_ms: Keyword.get(opts, :ttl_ms, 5 * 60_000),
      max_flows: Keyword.get(opts, :max_flows, 10_000),
      sweep_interval_ms: Keyword.get(opts, :sweep_interval_ms, 60_000)
    }

    schedule(state)
    {:ok, Map.put(state, :started_at, state.clock.())}
  end

  @impl true
  def handle_call({:put, id, flow}, _from, state) do
    if :ets.info(state.flows, :size) >= state.max_flows do
      {:reply, {:error, :full}, state}
    else
      :ets.insert(state.flows, {:crypto.hash(:sha256, id), state.clock.(), flow})
      {:reply, :ok, state}
    end
  end

  def handle_call({:take, id}, _from, state) do
    reply =
      case :ets.take(state.flows, :crypto.hash(:sha256, id)) do
        [{_, created_at, flow}] ->
          if expired?(state, created_at, state.clock.()),
            do: {:error, :expired},
            else: {:ok, flow}

        [] ->
          {:error, :not_found}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = state.clock.()

    state.flows
    |> :ets.tab2list()
    |> Enum.each(fn {key, created_at, _} ->
      if expired?(state, created_at, now), do: :ets.delete(state.flows, key)
    end)

    schedule(state)
    {:noreply, state}
  end

  @doc false
  def now, do: System.monotonic_time(:millisecond)

  defp schedule(state), do: Process.send_after(self(), :sweep, state.sweep_interval_ms)

  defp expired?(state, created_at, now), do: now - created_at >= state.ttl_ms
end
