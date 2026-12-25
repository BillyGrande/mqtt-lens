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

  alias MqttLens.Auth.SafeCall

  @type flow :: %{state: binary(), nonce: binary(), pkce_verifier: binary()}

  # --- client ---------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Stores a new flow. `attrs` is an opaque map."
  @spec put(map()) :: {:ok, binary(), flow()} | {:error, :full}
  def put(attrs) when is_map(attrs) do
    flow = %{state: random(), nonce: random(), pkce_verifier: random()}
    id = random()

    # The call holds the hash of the flow ID, never the flow ID. format_status/1
    # reduces the message, so a crash report does not show the flow.
    with :ok <- call({:put, :crypto.hash(:sha256, id), flow}),
         do: {:ok, id, flow}
  end

  @doc "Returns the flow one time and deletes it."
  @spec take(term()) :: {:ok, flow()} | {:error, atom()}
  def take(id) when is_binary(id),
    do: call({:take, :crypto.hash(:sha256, id)})

  def take(_), do: {:error, :invalid}

  # A failed call exits with one of these atoms, never with the request.
  defp call(request) do
    SafeCall.call(__MODULE__, request, %{
      timeout: :auth_flows_timeout,
      noproc: :auth_flows_noproc,
      down: :auth_flows_down
    })
  end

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
    {:ok, state}
  end

  @impl true
  def handle_call({:put, key, flow}, _from, state)
      when is_binary(key) and is_map(flow) do
    if :ets.info(state.flows, :size) >= state.max_flows do
      {:reply, {:error, :full}, state}
    else
      :ets.insert(state.flows, {key, state.clock.(), flow})
      {:reply, :ok, state}
    end
  end

  def handle_call({:take, key}, _from, state) when is_binary(key) do
    reply =
      case :ets.take(state.flows, key) do
        [{_, created_at, flow}] ->
          if expired?(state, created_at, state.clock.()),
            do: {:error, :expired},
            else: {:ok, flow}

        [] ->
          {:error, :not_found}
      end

    {:reply, reply, state}
  end

  # Fail closed. An unknown call gets a reply and no log. The process stays up.
  def handle_call(_msg, _from, state), do: {:reply, {:error, :unexpected_call}, state}

  @impl true
  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  def handle_info(:sweep, state) do
    now = state.clock.()

    spec = [{{:_, :"$1", :_}, [{:>=, {:-, now, :"$1"}, state.ttl_ms}], [true]}]
    :ets.select_delete(state.flows, spec)

    schedule(state)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    status
    |> Map.take([:state, :message, :reason, :log])
    |> Map.new(fn {key, value} -> {key, redact(key, value)} end)
  end

  defguardp call?(msg) when is_tuple(msg) and tuple_size(msg) > 0 and is_atom(elem(msg, 0))

  defp redact(:state, state), do: counts(state)
  defp redact(:log, _), do: []
  # Only the call name. A call holds a token hash or a secret, so no argument.
  defp redact(:message, msg), do: if(call?(msg), do: {elem(msg, 0), :redacted}, else: :redacted)

  defp redact(:reason, reason) do
    name = if is_exception(reason), do: reason.__struct__, else: reason
    if is_atom(name), do: name, else: :redacted
  end

  defp counts(%{flows: table} = state) do
    %{
      flows: :ets.info(table, :size),
      max_flows: state.max_flows,
      ttl_ms: state.ttl_ms,
      sweep_interval_ms: state.sweep_interval_ms
    }
  end

  @doc false
  def now, do: System.monotonic_time(:millisecond)

  defp schedule(state), do: Process.send_after(self(), :sweep, state.sweep_interval_ms)

  defp expired?(state, created_at, now), do: now - created_at >= state.ttl_ms
end
