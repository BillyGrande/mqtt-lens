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

  A session also has the permission to send (`publish_scope`), the end of the
  send window and `session_ref`, the random name of the session in the logs
  (features/publish.md, P1.7, P6.12 and P7). They are set at create. No event
  and no activity changes them.

  Start options (a missing option has the spec value): `:clock` (0-arity
  function, milliseconds), `:idle_timeout_ms` (30 min), `:absolute_timeout_ms`
  (8 h), `:max_per_sub` (5), `:max_sessions` (10 000), `:sweep_interval_ms`
  (60 000).
  """
  use GenServer

  require Logger

  alias MqttLens.Auth.SafeCall
  alias MqttLens.Auth.Sessions.Session
  alias MqttLens.Authz.PublishScope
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
      :live_socket_id,
      :publish_scope,
      :session_ref,
      # Clock value of Sessions. nil: the window is closed.
      :send_window_ends_at
    ]

    @type t :: %__MODULE__{}
  end

  # --- client ---------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @type send_access :: %{
          sub: term(),
          roles: term(),
          session_ref: String.t(),
          publish_scope: PublishScope.t(),
          send_window: {:open, pos_integer()} | :closed
        }

  @doc """
  Creates a session. Returns the token, or `{:error, :full}`.

  Two keys of `attrs` are optional: `:publish_scope` (with no
  `MqttLens.Authz.PublishScope` the session permits nothing) and
  `:send_window_ms`, the length of the send window from now (with no positive
  integer the window is closed).
  """
  @spec create(map()) :: {:ok, binary()} | {:error, :full}
  def create(attrs) do
    with {:ok, token, _session_ref} <- create_with_ref(attrs), do: {:ok, token}
  end

  @doc "As `create/1`. It also returns the `session_ref` of the new session."
  @spec create_with_ref(map()) :: {:ok, binary(), String.t()} | {:error, :full}
  def create_with_ref(
        %{sub: _, email: _, name: _, roles: _, scope: _, id_token: id_token} = attrs
      ) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    # The id_token travels in a 0-arity function: inspect/1 and ~p do not show it.
    id_token_fun = fn -> id_token end
    attrs = Map.delete(attrs, :id_token)

    with {:ok, session_ref} <-
           call({:create, :crypto.hash(:sha256, token), attrs, id_token_fun}),
         do: {:ok, token, session_ref}
  end

  @doc """
  The values of the send checks, read from the session now. It is not an
  activity. A session that is not valid gives `{:error, reason}`, as `lookup/1`.
  """
  @spec send_access(term()) :: {:ok, send_access()} | {:error, atom()}
  def send_access(token) when is_binary(token),
    do: call({:send_access, :crypto.hash(:sha256, token)})

  def send_access(_), do: {:error, :invalid}

  @doc "Returns the session if it is valid. Does not change the last activity."
  @spec lookup(term()) :: {:ok, Session.t()} | {:error, atom()}
  def lookup(token) when is_binary(token),
    do: call({:lookup, :crypto.hash(:sha256, token)})

  def lookup(_), do: {:error, :invalid}

  @doc "Sets the last activity of a valid session to now."
  @spec touch(term()) :: :ok | {:error, atom()}
  def touch(token) when is_binary(token),
    do: call({:touch, :crypto.hash(:sha256, token)})

  def touch(_), do: {:error, :invalid}

  @doc "Deletes a session (also an unknown one) and broadcasts \"disconnect\"."
  @spec delete(term()) :: :ok | {:error, atom()}
  def delete(token) when is_binary(token),
    do: call({:delete, :crypto.hash(:sha256, token)})

  def delete(_), do: {:error, :invalid}

  # A failed call exits with one of these atoms, never with the request.
  defp call(request) do
    SafeCall.call(__MODULE__, request, %{
      timeout: :auth_sessions_timeout,
      noproc: :auth_sessions_noproc,
      down: :auth_sessions_down
    })
  end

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
    {:ok, state}
  end

  @impl true
  def handle_call({:create, hash, attrs, id_token_fun}, _from, state)
      when is_binary(hash) and is_map(attrs) and is_function(id_token_fun, 0) do
    if :ets.info(state.sessions, :size) >= state.max_sessions do
      {:reply, {:error, :full}, state}
    else
      evict_oldest(state, attrs.sub)
      now = state.clock.()

      session = %Session{
        sub: attrs.sub,
        email: attrs.email,
        name: attrs.name,
        roles: attrs.roles,
        scope: attrs.scope,
        id_token: id_token_fun.(),
        created_at: now,
        last_active_at: now,
        live_socket_id: "sessions:" <> Base.encode16(hash, case: :lower),
        publish_scope: publish_scope(attrs),
        session_ref: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
        send_window_ends_at: window_end(attrs, now)
      }

      :ets.insert(state.sessions, {hash, session})
      :ets.insert(state.by_sub, {attrs.sub, now, hash})
      {:reply, {:ok, session.session_ref}, state}
    end
  end

  def handle_call({:lookup, hash}, _from, state) when is_binary(hash) do
    {:reply, fetch_valid(state, hash), state}
  end

  def handle_call({:send_access, hash}, _from, state) when is_binary(hash) do
    reply =
      with {:ok, session} <- fetch_valid(state, hash) do
        access = Map.take(session, [:sub, :roles, :session_ref, :publish_scope])
        {:ok, Map.put(access, :send_window, send_window(session, state.clock.()))}
      end

    {:reply, reply, state}
  end

  def handle_call({:touch, hash}, _from, state) when is_binary(hash) do
    reply =
      with {:ok, session} <- fetch_valid(state, hash) do
        :ets.insert(state.sessions, {hash, %{session | last_active_at: state.clock.()}})
        :ok
      end

    {:reply, reply, state}
  end

  def handle_call({:delete, hash}, _from, state) when is_binary(hash) do
    remove(state, hash)
    {:reply, :ok, state}
  end

  # Fail closed. An unknown call gets a reply and no log. The process stays up.
  def handle_call(_msg, _from, state), do: {:reply, {:error, :unexpected_call}, state}

  @impl true
  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  def handle_info(:sweep, state) do
    now = state.clock.()

    spec = [
      {{:_, %{last_active_at: :"$1", created_at: :"$2"}},
       [
         {:orelse, {:>=, {:-, now, :"$1"}, state.idle_timeout_ms},
          {:>=, {:-, now, :"$2"}, state.absolute_timeout_ms}}
       ], [:"$_"]}
    ]

    state.sessions
    |> :ets.select(spec)
    |> Enum.each(fn {hash, _session} -> remove(state, hash) end)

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

  defp counts(%{sessions: table} = state) do
    %{
      sessions: :ets.info(table, :size),
      max_sessions: state.max_sessions,
      max_per_sub: state.max_per_sub,
      sweep_interval_ms: state.sweep_interval_ms
    }
  end

  # --- helpers --------------------------------------------------------------

  @doc false
  def now, do: System.monotonic_time(:millisecond)

  defp schedule(state), do: Process.send_after(self(), :sweep, state.sweep_interval_ms)

  # Fail closed: only a PublishScope can permit a topic.
  defp publish_scope(%{publish_scope: %PublishScope{} = scope}), do: scope
  defp publish_scope(_attrs), do: %PublishScope{}

  # The clock can be negative, so a closed window is nil and not a number.
  defp window_end(%{send_window_ms: ms}, now) when is_integer(ms) and ms > 0, do: now + ms
  defp window_end(_attrs, _now), do: nil

  defp send_window(%{send_window_ends_at: ends_at}, now)
       when is_integer(ends_at) and ends_at > now,
       do: {:open, ends_at - now}

  defp send_window(_session, _now), do: :closed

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
