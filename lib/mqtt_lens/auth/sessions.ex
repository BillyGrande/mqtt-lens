defmodule MqttLens.Auth.Sessions do
  @moduledoc """
  Server-side session store (ETS).

  The session token is 256 bit from `:crypto.strong_rand_bytes/1`. The ETS key
  is SHA-256(token), so no table holds a usable token. The tables are
  `:protected` and owned by this process: only this process writes them.

  Each deletion (delete, per-sub limit, expiry, sweeper) deletes the ETS row
  first. Then it broadcasts "disconnect" on the `live_socket_id` of the
  session. A failed broadcast logs one fixed event and does not stop the
  process.

  Start options (a missing option has the spec value): `:clock` (0-arity
  function, milliseconds), `:idle_timeout_ms` (30 min), `:absolute_timeout_ms`
  (8 h), `:max_per_sub` (5), `:max_sessions` (10 000), `:sweep_interval_ms`
  (60 000).
  """
  use GenServer

  require Logger

  alias MqttLens.Auth.Sessions.Session
  alias Phoenix.Channel.Server, as: ChannelServer

  @pubsub MqttLens.PubSub

  defmodule Session do
    @moduledoc """
    A server-side session. It has no access token and no refresh token.
    `inspect/1` hides the id_token and the socket ID.
    """
    @derive {Inspect, except: [:id_token, :live_socket_id]}
    @enforce_keys [:sub, :created_at, :last_active_at, :live_socket_id]
    defstruct [
      :sub,
      :email,
      :name,
      :roles,
      :scope,
      :id_token,
      :created_at,
      :last_active_at,
      :live_socket_id
    ]

    @type t :: %__MODULE__{}
  end

  # --- client ---------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Creates a session. Returns the token, or `{:error, :full}`."
  @spec create(map()) :: {:ok, binary()} | {:error, :full}
  def create(%{sub: _, email: _, name: _, roles: _, scope: _, id_token: _} = attrs) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    GenServer.call(__MODULE__, {:create, token, attrs})
  end

  @doc "Returns the session if it is valid. Does not change the last activity."
  @spec lookup(term()) :: {:ok, Session.t()} | {:error, atom()}
  def lookup(token) when is_binary(token), do: GenServer.call(__MODULE__, {:lookup, token})
  def lookup(_), do: {:error, :invalid}

  @doc "Sets the last activity of a valid session to now."
  @spec touch(term()) :: :ok | {:error, atom()}
  def touch(token) when is_binary(token), do: GenServer.call(__MODULE__, {:touch, token})
  def touch(_), do: {:error, :invalid}

  @doc "Deletes a session (also an unknown one) and broadcasts \"disconnect\"."
  @spec delete(binary()) :: :ok
  def delete(token) when is_binary(token), do: GenServer.call(__MODULE__, {:delete, token})

  # --- server ---------------------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      sessions: :ets.new(:mqtt_lens_sessions, [:set, :protected]),
      by_sub: :ets.new(:mqtt_lens_sessions_by_sub, [:bag, :protected]),
      clock: Keyword.get(opts, :clock, &__MODULE__.now/0),
      idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, 30 * 60_000),
      absolute_timeout_ms: Keyword.get(opts, :absolute_timeout_ms, 8 * 60 * 60_000),
      max_per_sub: Keyword.get(opts, :max_per_sub, 5),
      max_sessions: Keyword.get(opts, :max_sessions, 10_000),
      sweep_interval_ms: Keyword.get(opts, :sweep_interval_ms, 60_000)
    }

    schedule(state)
    {:ok, Map.put(state, :started_at, state.clock.())}
  end

  @impl true
  def handle_call({:create, token, attrs}, _from, state) do
    if :ets.info(state.sessions, :size) >= state.max_sessions do
      {:reply, {:error, :full}, state}
    else
      evict_oldest(state, attrs.sub)
      hash = :crypto.hash(:sha256, token)
      now = state.clock.()

      session = %Session{
        sub: attrs.sub,
        email: attrs.email,
        name: attrs.name,
        roles: attrs.roles,
        scope: attrs.scope,
        id_token: attrs.id_token,
        created_at: now,
        last_active_at: now,
        live_socket_id: "sessions:" <> Base.encode16(hash, case: :lower)
      }

      :ets.insert(state.sessions, {hash, session})
      :ets.insert(state.by_sub, {attrs.sub, now, hash})
      {:reply, {:ok, token}, state}
    end
  end

  def handle_call({:lookup, token}, _from, state) do
    {:reply, fetch_valid(state, :crypto.hash(:sha256, token)), state}
  end

  def handle_call({:touch, token}, _from, state) do
    hash = :crypto.hash(:sha256, token)

    reply =
      with {:ok, session} <- fetch_valid(state, hash) do
        :ets.insert(state.sessions, {hash, %{session | last_active_at: state.clock.()}})
        :ok
      end

    {:reply, reply, state}
  end

  def handle_call({:delete, token}, _from, state) do
    remove(state, :crypto.hash(:sha256, token))
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = state.clock.()

    state.sessions
    |> :ets.tab2list()
    |> Enum.each(fn {hash, session} ->
      if expired?(state, session, now), do: remove(state, hash)
    end)

    schedule(state)
    {:noreply, state}
  end

  # --- helpers --------------------------------------------------------------

  @doc false
  def now, do: System.monotonic_time(:millisecond)

  defp schedule(state), do: Process.send_after(self(), :sweep, state.sweep_interval_ms)

  defp fetch_valid(state, hash) do
    case :ets.lookup(state.sessions, hash) do
      [{^hash, session}] ->
        if expired?(state, session, state.clock.()) do
          remove(state, hash)
          {:error, :expired}
        else
          {:ok, session}
        end

      [] ->
        {:error, :not_found}
    end
  end

  defp expired?(state, session, now) do
    now - session.last_active_at >= state.idle_timeout_ms or
      now - session.created_at >= state.absolute_timeout_ms
  end

  # Deletes the oldest session of the sub when the sub is at its maximum.
  defp evict_oldest(state, sub) do
    rows = :ets.lookup(state.by_sub, sub)

    if length(rows) >= state.max_per_sub do
      {_, _, hash} = Enum.min(rows)
      remove(state, hash)
    end
  end

  # Deletes the row first, then broadcasts (fail closed).
  defp remove(state, hash) do
    case :ets.take(state.sessions, hash) do
      [{^hash, session}] ->
        :ets.match_delete(state.by_sub, {session.sub, :_, hash})
        broadcast_disconnect(session.live_socket_id)

      [] ->
        :ok
    end
  end

  defp broadcast_disconnect(live_socket_id) do
    :ok = ChannelServer.broadcast(@pubsub, live_socket_id, "disconnect", %{})
  catch
    _, _ -> Logger.error("auth sessions: disconnect broadcast failed")
  end
end
