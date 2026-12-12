defmodule MqttLensWeb.PageController do
  use MqttLensWeb, :controller

  @doc ~s{The static login page (routes.md "Login page"). It uses no session data.}
  def login(conn, _params) do
    render(conn, :login)
  end
end
