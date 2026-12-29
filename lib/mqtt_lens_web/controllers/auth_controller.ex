defmodule MqttLensWeb.AuthController do
  @moduledoc """
  `GET /auth/login`, `GET /auth/callback`, `DELETE /auth/logout` and
  `GET /auth/logged-out` (features/oidc-login.md "Login flow" steps 1 to 3,
  features/authorization.md "Scope at login", features/routes.md "Local logout
  page").

    * `login/2` makes a flow in `MqttLens.Auth.Flows`, puts the flow ID in
      the `__Host-mlens-flow` cookie and redirects to the
      `authorization_endpoint` of the provider (Authorization Code + PKCE).
      With sending on, `require_fresh_login` and the query `send=1`, the
      request also has `max_age` (features/publish.md, P7.8).
    * `callback/2` gives 503 to a request with a flow cookie when the provider
      is not ready. This check comes first: the flow is not used and the cookie
      stays. Then it takes the flow of the cookie (one use), checks the state,
      sends the code to the provider (`MqttLens.Auth.Oidc.exchange_code/4`),
      maps the groups to roles and a Scope, and makes a session. No role
      gives the generic 403 page and no session. With
      `groups_source = "userinfo"` the groups come from the userinfo
      response; a failure of that step also gives the 403 page.
      A new login ends the earlier session of the same browser: after the
      provider answer proves the identity (role, no role or a failed userinfo
      step), `callback/2` deletes the session of the token in the session
      cookie, before it makes a new one. The 403 and 503 ("no free session")
      responses also drop the cookie. A callback that fails before that point
      changes no session.
    * `logout/2` deletes the session (this closes its sockets) and drops the
      cookie. Then it does RP-initiated logout (`logout = "auto"` and a known
      `end_session_endpoint`), else local logout. With no valid session it
      redirects to "/login" and makes no provider request.
    * `logged_out/2` shows the static page of local and RP-initiated logout.

  With sending on, the session also gets the permission to send and the send
  window (features/publish.md, P1.7 and P7).

  The config comes from the app env keys `:oidc` (the map of
  `MqttLens.Config.Oidc.load!/2`), `:roles` and `:publish` (the map of
  `MqttLens.Config.Publish`, or no value). The log events are
  `login_success`, `login_denied`, `login_failed` and `logout` (metadata
  `:event`).
  A log line never has a token, a code, a state, a nonce, a verifier or a
  cookie value.
  """
  use MqttLensWeb, :controller

  require Logger

  alias MqttLens.Auth.Flows
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias Plug.Conn.Status

  # The session key that MqttLensWeb.Auth.log_in/2 writes.
  @token_key "session_token"
  @flow_cookie "__Host-mlens-flow"
  @flow_cookie_opts [
    http_only: true,
    secure: true,
    same_site: "Lax",
    path: "/",
    max_age: 300
  ]

  @doc "Starts the Authorization Code + PKCE flow."
  def login(conn, params) do
    config = oidc_config()

    with true <- Oidc.ready?() || {:error, :not_ready},
         {:ok, flow_id, flow} <- Flows.put(%{}),
         {:ok, url} <- Oidc.authorization_url(Oidc, flow, config, max_age(params)) do
      conn
      |> put_resp_cookie(@flow_cookie, flow_id, @flow_cookie_opts)
      |> redirect(external: url)
    else
      {:error, _reason} -> send_status(conn, 503)
    end
  end

  # Only for the login link of the send form: `send` with the exact value "1".
  defp max_age(%{"send" => "1"}) do
    case publish_config() do
      %{enabled: true, require_fresh_login: true, send_window_minutes: minutes} -> minutes * 60
      _other -> nil
    end
  end

  defp max_age(_params), do: nil

  @doc "Checks the provider response and makes the session."
  def callback(conn, params) do
    # A cookie with any value counts, also an empty one.
    if Map.has_key?(conn.req_cookies, @flow_cookie) and not Oidc.ready?() do
      send_status(conn, 503)
    else
      finish_callback(conn, params)
    end
  end

  defp finish_callback(conn, params) do
    conn = delete_resp_cookie(conn, @flow_cookie, Keyword.delete(@flow_cookie_opts, :max_age))
    config = oidc_config()

    with {:ok, flow} <- take_flow(conn),
         :ok <- check_state(params["state"], flow),
         {:ok, result} <- Oidc.exchange_code(Oidc, params["code"], flow, config) do
      conn |> end_earlier_session() |> log_in(result, config)
    else
      {:error, :no_flow} ->
        send_status(conn, 400)

      {:error, :not_ready} ->
        send_status(conn, 503)

      {:error, {:userinfo, reason}} ->
        conn |> end_earlier_session() |> login_failed(reason) |> forbidden()

      {:error, reason} ->
        conn |> login_failed(reason) |> send_status(400)
    end
  end

  @doc "Deletes the session, then does RP-initiated logout or local logout."
  def logout(conn, _params) do
    token = get_session(conn, @token_key)

    case Sessions.lookup(token) do
      {:ok, session} ->
        # Delete first: the local session ends also when a later step fails.
        :ok = Sessions.delete(token)
        log_event(:logout, "sub=#{inspect(session.sub)}")

        conn
        |> MqttLensWeb.Auth.log_out()
        |> end_provider_session(session.id_token, oidc_config())

      {:error, _reason} ->
        conn
        |> MqttLensWeb.Auth.log_out()
        |> see_other(to: ~p"/login")
    end
  end

  @doc "The static logged-out page. It uses no session, parameter or cookie."
  def logged_out(conn, _params) do
    conn
    |> put_view(html: MqttLensWeb.AuthHTML)
    |> render(:logged_out)
  end

  # A provider that is not ready or has no end_session_endpoint: local logout.
  defp end_provider_session(conn, id_token, %{logout: "auto"} = config) do
    case Oidc.end_session_url(Oidc, id_token, config) do
      {:ok, url} -> see_other(conn, external: url)
      {:error, _reason} -> local_logout(conn)
    end
  end

  defp end_provider_session(conn, _id_token, %{logout: "local"}), do: local_logout(conn)

  defp local_logout(conn), do: see_other(conn, to: ~p"/auth/logged-out")

  # 303: the browser follows with a GET (post/redirect/get).
  defp see_other(conn, target) do
    conn
    |> put_status(303)
    |> redirect(target)
  end

  defp take_flow(conn) do
    case Flows.take(conn.req_cookies[@flow_cookie]) do
      {:ok, flow} -> {:ok, flow}
      {:error, _reason} -> {:error, :no_flow}
    end
  end

  defp check_state(state, flow) when is_binary(state) do
    if Plug.Crypto.secure_compare(state, flow.state), do: :ok, else: {:error, :bad_state}
  end

  defp check_state(_state, _flow), do: {:error, :bad_state}

  # The token can be absent, unknown or expired: each result is accepted.
  defp end_earlier_session(conn) do
    _ = Sessions.delete(get_session(conn, @token_key))
    conn
  end

  defp log_in(conn, %{claims: claims, id_token: id_token} = result, config) do
    roles_config = Application.get_env(:mqtt_lens, :roles, [])
    sub = claims["sub"]
    # :group_claims is there only with groups_source = "userinfo".
    groups = result |> Map.get(:group_claims, claims) |> Oidc.groups(config.groups_claim)

    case Authz.roles_for_groups(roles_config, groups) do
      [] ->
        log_event(
          :login_denied,
          "sub=#{inspect(sub)} groups=#{inspect(groups)} reason=no_role"
        )

        forbidden(conn)

      roles ->
        attrs = %{
          sub: sub,
          email: claims["email"],
          name: claims["name"],
          roles: roles,
          scope: Authz.compile(roles_config, groups),
          id_token: id_token,
          publish_scope: publish_scope(publish_config(), roles_config, groups)
        }

        create_session(conn, attrs, claims)
    end
  end

  # With sending off the publish lists are not compiled.
  defp publish_scope(%{enabled: true}, roles_config, groups),
    do: PublishScope.compile(roles_config, groups)

  defp publish_scope(_publish, _roles_config, _groups), do: %PublishScope{}

  defp create_session(conn, attrs, claims) do
    # The window starts with the session: calculate it immediately before create.
    window_ms = Oidc.send_window_ms(claims, publish_config())

    case Sessions.create_with_ref(Map.put(attrs, :send_window_ms, window_ms)) do
      {:ok, token, session_ref} ->
        log_event(
          :login_success,
          "sub=#{inspect(attrs.sub)} email=#{inspect(attrs.email)} " <>
            "roles=#{inspect(attrs.roles)} session_ref=#{session_ref}"
        )

        conn
        |> MqttLensWeb.Auth.log_in(token)
        |> redirect(to: ~p"/")

      {:error, _reason} ->
        conn
        |> MqttLensWeb.Auth.log_out()
        |> login_failed(:sessions_full)
        |> send_status(503)
    end
  end

  # `reason` is always an atom: it holds no token, code or claim value.
  defp login_failed(conn, reason) do
    log_event(:login_failed, "reason=#{reason}")
    conn
  end

  # The text starts with the event name, because the console format does not
  # print the event key. The key is for log handlers.
  defp log_event(event, text) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.info("#{event} " <> text, event: event)
  end

  defp forbidden(conn) do
    conn
    |> MqttLensWeb.Auth.log_out()
    |> put_status(403)
    |> put_view(html: MqttLensWeb.AuthHTML)
    |> render(:forbidden)
  end

  defp send_status(conn, status) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, Status.reason_phrase(status))
  end

  defp oidc_config, do: Application.fetch_env!(:mqtt_lens, :oidc)

  defp publish_config, do: Application.get_env(:mqtt_lens, :publish)
end
