defmodule MqttLensWeb.Router do
  use MqttLensWeb, :router

  require Logger

  alias MqttLensWeb.ClientIp
  alias MqttLensWeb.Plugs.SecurityHeaders

  # The rate limit of /auth/* per client (features/web-security.md, "Request
  # limits"). A client is one IPv4 address or one IPv6 /64 network. This is the
  # first pipeline of these routes, so a refused request reads no session and
  # changes no state.
  pipeline :auth_rate_limit do
    plug :limit_auth
  end

  # 10 per minute, burst 5: 1 token per second, 30 tokens, 6 for each request.
  # One bucket per client for all routes. It raises when the limiter does not
  # run (fail closed). The log line has the full client address.
  defp limit_auth(conn, _opts) do
    ip = ClientIp.client_ip(conn, Application.get_env(:mqtt_lens, :trusted_proxies, []))

    case MqttLens.RateLimit.hit({:auth, client_key(ip)}, 1, 30, 6) do
      {:allow, _tokens} ->
        conn

      {:deny, _wait_ms} ->
        # The text has the event name, because the console format does not
        # print the event key. The key is for log handlers.
        # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
        Logger.info("rate_limited ip=#{:inet.ntoa(ip)}", event: :rate_limited)

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(429, "Too many requests.")
        |> halt()
    end
  end

  # One IPv6 client normally has a full /64, so the first 64 bits are the client.
  # The tag keeps these keys different from the IPv4 addresses. client_ip/2
  # already gives an IPv4-mapped address as IPv4.
  defp client_key({a, b, c, d, _, _, _, _}), do: {:net64, a, b, c, d}
  defp client_key(ipv4), do: ipv4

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

  # For a static page that is the same for each request: no session, flash or
  # CSRF token, so no cookie is read or written. Use it for GET routes only.
  pipeline :static_page do
    plug :put_format, "html"

    # The same strict baseline as :browser, then the full policy.
    plug :put_secure_browser_headers, %{
      "content-security-policy" => "default-src 'none'; frame-ancestors 'none'",
      "strict-transport-security" => "max-age=63072000; includeSubDomains",
      "referrer-policy" => "no-referrer",
      "cross-origin-opener-policy" => "same-origin",
      "cross-origin-resource-policy" => "same-origin"
    }

    plug :secure_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", MqttLensWeb do
    pipe_through :browser

    get "/login", PageController, :login

    # All LiveViews are in this live_session (features/routes.md). The
    # session comes from the cookie (static render) or from connect_info
    # (socket connect), never from a live_session :session option.
    live_session :authenticated, on_mount: [{MqttLensWeb.Auth, :require_session}] do
      live "/", TopicsLive, :index
    end
  end

  # The OIDC login flow (features/oidc-login.md "Login flow").
  scope "/auth", MqttLensWeb do
    pipe_through [:auth_rate_limit, :browser]

    get "/login", AuthController, :login
    get "/callback", AuthController, :callback
    delete "/logout", AuthController, :logout
  end

  scope "/auth", MqttLensWeb do
    pipe_through [:auth_rate_limit, :static_page]

    get "/logged-out", AuthController, :logged_out
  end

  # Other scopes may use custom stacks.
  # scope "/api", MqttLensWeb do
  #   pipe_through :api
  # end
end
