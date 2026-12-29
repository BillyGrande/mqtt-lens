defmodule MqttLensWeb.Auth do
  @moduledoc """
  The web side of the session (features/sessions.md, features/routes.md).

  The Phoenix session (the `__Host-mlens` cookie) holds only the session
  token and the `live_socket_id`. All user data stays in
  `MqttLens.Auth.Sessions`.

    * `log_in/2` renews the Phoenix session (session fixation) and puts the
      token and the `live_socket_id`.
    * `log_out/1` drops the Phoenix session.
    * `on_mount(:require_session, ...)` looks up the token. With no valid
      session the LiveView redirects to "/login". With a valid session it
      assigns `current_user` (sub, email, name, roles) and `scope`, never the
      id_token. It also assigns `session_ref` and `send_access`, a 0-arity
      function that reads the send values of the session again with
      `Sessions.send_access/1`. A connected LiveView then:
        - checks its session every `session_check_interval_ms` (config
          `:mqtt_lens, MqttLensWeb.Auth`, default 60 000),
        - calls `Sessions.touch/1` on each user event (not on server
          messages),
        - stops on the "disconnect" broadcast on its `live_socket_id`,
        - has the socket and event limits of `MqttLensWeb.LiveLimits`.
  """
  import Plug.Conn

  alias MqttLens.Auth.Sessions
  alias MqttLensWeb.LiveLimits
  alias Phoenix.LiveView
  alias Phoenix.Socket.Broadcast

  @token_key "session_token"
  @login_path "/login"
  @check_msg :mqtt_lens_session_check
  @default_check_interval_ms 60_000

  @doc "Renews the Phoenix session and puts the token and `live_socket_id`."
  @spec log_in(Plug.Conn.t(), binary()) :: Plug.Conn.t()
  def log_in(conn, token) when is_binary(token) do
    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_session(@token_key, token)
    |> put_session(:live_socket_id, live_socket_id(token))
  end

  @doc "Drops the Phoenix session."
  @spec log_out(Plug.Conn.t()) :: Plug.Conn.t()
  def log_out(conn) do
    conn
    |> clear_session()
    |> configure_session(drop: true)
  end

  @doc """
  The server-side session of the Phoenix session map. It does not change the
  last activity. The map is nil for a request with no readable session cookie.
  """
  @spec lookup_session(map() | nil) :: {:ok, Sessions.Session.t()} | {:error, atom()}
  def lookup_session(%{} = session), do: Sessions.lookup(Map.get(session, @token_key))
  def lookup_session(_), do: {:error, :invalid}

  @doc false
  def on_mount(:require_session, _params, session, socket) do
    token = Map.get(session, @token_key)

    case lookup_session(session) do
      {:ok, user_session} ->
        socket =
          socket
          |> Phoenix.Component.assign(:current_user, current_user(user_session))
          |> Phoenix.Component.assign(:scope, user_session.scope)
          |> Phoenix.Component.assign(:session_ref, user_session.session_ref)
          |> Phoenix.Component.assign(:send_access, send_access(token))
          |> watch(token, user_session)

        {:cont, socket}

      {:error, _reason} ->
        {:halt, LiveView.redirect(socket, to: @login_path)}
    end
  end

  # The token stays in the closure, so no assign shows it.
  defp send_access(token), do: fn -> Sessions.send_access(token) end

  defp current_user(user_session),
    do: Map.take(user_session, [:sub, :email, :name, :roles])

  defp live_socket_id(token),
    do: "sessions:" <> Base.encode16(:crypto.hash(:sha256, token), case: :lower)

  # The hooks hold the token in a closure, so the token is not in the assigns.
  defp watch(socket, token, %{live_socket_id: live_socket_id, sub: sub}) do
    if LiveView.connected?(socket) do
      :ok = Phoenix.PubSub.subscribe(MqttLens.PubSub, live_socket_id)
      schedule_check()

      # The limit hook is first, so an ignored event runs no other hook.
      socket
      |> LiveLimits.attach(live_socket_id, sub)
      |> LiveView.attach_hook(:mqtt_lens_session_touch, :handle_event, &touch(&1, &2, &3, token))
      |> LiveView.attach_hook(:mqtt_lens_session_check, :handle_info, &check(&1, &2, token))
    else
      socket
    end
  end

  # A user event is user activity. Server messages are not.
  defp touch(_event, _params, socket, token) do
    _ = Sessions.touch(token)
    {:cont, socket}
  end

  # The periodic check does not touch the session.
  defp check(@check_msg, socket, token) do
    case Sessions.lookup(token) do
      {:ok, _session} ->
        schedule_check()
        {:halt, socket}

      {:error, _reason} ->
        {:halt, LiveView.redirect(socket, to: @login_path)}
    end
  end

  # Auth.Sessions deleted the session: stop the LiveView.
  defp check(%Broadcast{event: "disconnect"}, socket, _token),
    do: {:halt, LiveView.redirect(socket, to: @login_path)}

  defp check(_msg, socket, _token), do: {:cont, socket}

  defp schedule_check do
    interval =
      :mqtt_lens
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:session_check_interval_ms, @default_check_interval_ms)

    Process.send_after(self(), @check_msg, interval)
  end
end
