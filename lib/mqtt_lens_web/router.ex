defmodule MqttLensWeb.Router do
  use MqttLensWeb, :router

  alias MqttLensWeb.Plugs.SecurityHeaders

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {MqttLensWeb.Layouts, :root}
    plug :protect_from_forgery

    # A strict baseline (a literal map, so that it is visible to review tools).
    plug :put_secure_browser_headers, %{
      "content-security-policy" => "default-src 'none'; frame-ancestors 'none'",
      "strict-transport-security" => "max-age=63072000; includeSubDomains",
      "referrer-policy" => "no-referrer",
      "cross-origin-opener-policy" => "same-origin",
      "cross-origin-resource-policy" => "same-origin"
    }

    # The full policy with the public host and the Keycloak origin (runtime values).
    plug :secure_headers
  end

  defp secure_headers(conn, _opts) do
    put_secure_browser_headers(conn, SecurityHeaders.headers())
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", MqttLensWeb do
    pipe_through :browser

    get "/login", PageController, :login

    # The OIDC login flow (features/oidc-login.md "Login flow").
    get "/auth/login", AuthController, :login
    get "/auth/callback", AuthController, :callback

    # All LiveViews are in this live_session (features/routes.md). The
    # session comes from the cookie (static render) or from connect_info
    # (socket connect), never from a live_session :session option.
    live_session :authenticated, on_mount: [{MqttLensWeb.Auth, :require_session}] do
      live "/", TopicsLive, :index
    end
  end

  # Other scopes may use custom stacks.
  # scope "/api", MqttLensWeb do
  #   pipe_through :api
  # end
end
