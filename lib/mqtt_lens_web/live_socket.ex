defmodule MqttLensWeb.LiveSocket do
  @moduledoc """
  The `/live` socket. The upgrade needs a valid login session in the session
  cookie (features/sessions.md, "Socket lifetime"). Without it the server
  answers 403 and starts no WebSocket process.

  The session comes only from `connect_info`: it is nil for a missing or bad
  cookie and for a missing or wrong CSRF token. The check does not change the
  last activity of the session and writes no log line of its own.
  """
  use Phoenix.LiveView.Socket

  alias MqttLensWeb.Auth

  def connect(_params, socket, connect_info) do
    case Auth.lookup_session(connect_info[:session]) do
      {:ok, _session} -> {:ok, socket}
      {:error, _reason} -> :error
    end
  end
end
