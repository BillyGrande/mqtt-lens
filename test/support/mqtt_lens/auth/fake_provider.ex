defmodule MqttLens.Auth.FakeProvider do
  @moduledoc """
  A local fake OIDC provider for the `MqttLens.Auth.Oidc` tests (ml-afc.4)
  and the login tests (ml-afc.7).

  It is a Plug on Bandit at `http://127.0.0.1:<random port>`. It serves:

    * `<issuer>/.well-known/openid-configuration` (the discovery document),
    * `<issuer>/jwks` (a JWKS with RSA test keys, made at start; with the
      start option `:ec_kid` also one EC P-256 key),
    * `POST <issuer>/protocol/openid-connect/token` (the token endpoint,
      grant `authorization_code` with PKCE S256 only).

  The issuer is `http://127.0.0.1:<port>/realms/test`, so a worker for it
  needs `insecure_http_issuer: true`.

  The test controls the provider:

    * `put_discovery/2` changes the discovery document (a function that gets
      the default document and returns the new one, string keys).
    * `set_available/2` with `false` makes the discovery path return 503.
    * `put_kids/2` sets the `kid` values in the JWKS (key rotation).
    * `hits/2` gives the number of requests to a path (`:discovery`,
      `:jwks` or `:token`).

  The login side (ml-afc.7):

    * `authorize/2` stands in for the browser at the `authorization_endpoint`.
      It gets the query parameters of the redirect from `GET /auth/login`
      (string keys) and returns a one-use code. The provider keeps the
      `nonce`, `redirect_uri` and `code_challenge` of the code.
    * The token endpoint accepts the code one time. It checks the client
      (`client_secret_basic` or `client_secret_post` with `client_id` and
      `client_secret` of the struct), the `redirect_uri` and the PKCE
      verifier. Then it returns an access token, a refresh token and a
      signed ID token. The access and refresh tokens are random per response.
    * `put_id_token_claims/2` changes the ID token claims (a function that
      gets the default claims, string keys).
    * `put_signing/2` selects how the ID token is signed (see `t:signing/0`).
    * `put_token_delay/2` makes the token endpoint wait before it answers.
    * `token_requests/1` gives the token requests (client authentication
      method and the form parameters without the client secret).
    * `issued_tokens/1` gives the token responses that the provider sent.

  Call `start!/1` from the test process. It uses `start_supervised!/1`, so
  ExUnit stops the provider at the end of the test.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  defstruct [:issuer, :origin, :port, :state, :client_id, :client_secret]

  @type t :: %__MODULE__{
          issuer: String.t(),
          origin: String.t(),
          port: :inet.port_number(),
          state: pid(),
          client_id: String.t(),
          client_secret: String.t()
        }

  @typedoc """
  How the token endpoint signs the ID token:

    * `"RS256"`, `"PS256"`, `"RS384"`, `"RS512"`: the RSA key of the JWKS
      (kid = the first kid).
    * `"ES256"`: the EC key of the JWKS (start option `:ec_kid`).
    * `"HS256"`, `"HS384"`, `"HS512"`: HMAC with the client secret.
    * `"none"`: an unsecured JWT (`alg` none, empty signature).
    * `:wrong_key`: RS256 with an RSA key that is not in the JWKS (same kid).
    * `:tampered`: a correct RS256 token, then the payload is changed
      (`sub` = "admin") and the signature is kept.
  """
  @type signing :: String.t() | :wrong_key | :tampered

  @realm_path "/realms/test"
  @token_path "/protocol/openid-connect/token"
  @client_id "mqtt-lens"
  @client_secret "fake-provider-client-secret"

  @doc """
  Start a fake provider. Options:

    * `:kids` - the initial `kid` values of the JWKS (default `["k1"]`).
    * `:available` - `false` makes discovery return 503 (default `true`).
    * `:ec_kid` - when set, the JWKS also has one EC P-256 key with this kid
      (for `"ES256"`). Default: no EC key.
    * `:rsa_jwk_alg` - the `alg` of the RSA keys in the JWKS (default
      `"RS256"`; `nil` gives no `alg` member).
    * `:client_id`, `:client_secret` - the client that the token endpoint
      accepts (default `"mqtt-lens"` and a fixed test secret).
  """
  @spec start!(keyword()) :: t()
  def start!(opts \\ []) do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    ec_kid = Keyword.get(opts, :ec_kid)
    ec_key = if ec_kid, do: :public_key.generate_key({:namedCurve, :secp256r1})
    client_id = Keyword.get(opts, :client_id, @client_id)
    client_secret = Keyword.get(opts, :client_secret, @client_secret)

    state =
      start_supervised!(
        {Agent,
         fn ->
           %{
             issuer: nil,
             discovery_fun: & &1,
             available: Keyword.get(opts, :available, true),
             kids: Keyword.get(opts, :kids, ["k1"]),
             key: key,
             hits: %{},
             ec_kid: ec_kid,
             ec_key: ec_key,
             rsa_jwk_alg: Keyword.get(opts, :rsa_jwk_alg, "RS256"),
             client_id: client_id,
             client_secret: client_secret,
             codes: %{},
             claims_fun: & &1,
             signing: "RS256",
             token_delay_ms: 0,
             token_requests: [],
             issued: []
           }
         end}
        |> Supervisor.child_spec(id: {__MODULE__, :state, make_ref()})
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {__MODULE__.Router, state},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
        |> Supervisor.child_spec(id: {__MODULE__, :server, make_ref()})
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    origin = "http://127.0.0.1:#{port}"
    issuer = origin <> @realm_path
    Agent.update(state, &%{&1 | issuer: issuer})

    %__MODULE__{
      issuer: issuer,
      origin: origin,
      port: port,
      state: state,
      client_id: client_id,
      client_secret: client_secret
    }
  end

  @doc "The default discovery document of the provider (string keys)."
  @spec default_discovery(String.t()) :: map()
  def default_discovery(issuer) do
    %{
      "issuer" => issuer,
      "authorization_endpoint" => issuer <> "/protocol/openid-connect/auth",
      "token_endpoint" => issuer <> @token_path,
      "userinfo_endpoint" => issuer <> "/protocol/openid-connect/userinfo",
      "jwks_uri" => issuer <> "/jwks",
      "end_session_endpoint" => issuer <> "/protocol/openid-connect/logout",
      "response_types_supported" => ["code"],
      "subject_types_supported" => ["public"],
      "id_token_signing_alg_values_supported" => ["RS256"],
      "code_challenge_methods_supported" => ["S256"],
      "token_endpoint_auth_methods_supported" => ["client_secret_basic", "client_secret_post"],
      "grant_types_supported" => ["authorization_code"],
      "scopes_supported" => ["openid"]
    }
  end

  @doc "Change the discovery document. `fun` gets the default document."
  @spec put_discovery(t(), (map() -> map())) :: :ok
  def put_discovery(%__MODULE__{state: state}, fun) when is_function(fun, 1),
    do: Agent.update(state, &%{&1 | discovery_fun: fun})

  @doc "`false` makes the discovery path return 503."
  @spec set_available(t(), boolean()) :: :ok
  def set_available(%__MODULE__{state: state}, available?) when is_boolean(available?),
    do: Agent.update(state, &%{&1 | available: available?})

  @doc "Set the `kid` values of the JWKS."
  @spec put_kids(t(), [String.t()]) :: :ok
  def put_kids(%__MODULE__{state: state}, kids) when is_list(kids),
    do: Agent.update(state, &%{&1 | kids: kids})

  @doc "The number of requests to `:discovery`, `:jwks` or `:token`."
  @spec hits(t(), :discovery | :jwks | :token) :: non_neg_integer()
  def hits(%__MODULE__{state: state}, what),
    do: Agent.get(state, &Map.get(&1.hits, what, 0))

  @doc """
  The browser step at the `authorization_endpoint`: `params` are the query
  parameters of the redirect (string keys). Returns a one-use code.
  """
  @spec authorize(t(), map()) :: String.t()
  def authorize(%__MODULE__{state: state}, params) when is_map(params) do
    code = random()
    Agent.update(state, &%{&1 | codes: Map.put(&1.codes, code, params)})
    code
  end

  @doc "Change the ID token claims. `fun` gets the default claims (string keys)."
  @spec put_id_token_claims(t(), (map() -> map())) :: :ok
  def put_id_token_claims(%__MODULE__{state: state}, fun) when is_function(fun, 1),
    do: Agent.update(state, &%{&1 | claims_fun: fun})

  @doc "Select how the token endpoint signs the ID token (see `t:signing/0`)."
  @spec put_signing(t(), signing()) :: :ok
  def put_signing(%__MODULE__{state: state}, signing),
    do: Agent.update(state, &%{&1 | signing: signing})

  @doc "The token endpoint waits `ms` milliseconds before it answers."
  @spec put_token_delay(t(), non_neg_integer()) :: :ok
  def put_token_delay(%__MODULE__{state: state}, ms) when is_integer(ms) and ms >= 0,
    do: Agent.update(state, &%{&1 | token_delay_ms: ms})

  @doc """
  The token requests, oldest first. Each is a map with `:auth`
  (`:client_secret_basic`, `:client_secret_post` or `:none`), `:client_id`,
  `:secret_ok` (the client secret was correct) and `:params` (the form
  parameters without `client_secret`).
  """
  @spec token_requests(t()) :: [map()]
  def token_requests(%__MODULE__{state: state}), do: Agent.get(state, & &1.token_requests)

  @doc """
  The token responses that the provider sent, oldest first. Each is a map with
  `"access_token"`, `"refresh_token"` and `"id_token"`.
  """
  @spec issued_tokens(t()) :: [map()]
  def issued_tokens(%__MODULE__{state: state}), do: Agent.get(state, & &1.issued)

  @doc false
  def token_path?(state, method, path) do
    method == "POST" and path == URI.parse(Agent.get(state, & &1.issuer)).path <> @token_path
  end

  @doc false
  # Returns {delay_ms, status, json_body}.
  def handle_token(state, authorization, body) do
    params = URI.decode_query(body)

    Agent.get_and_update(state, fn s ->
      {auth, id, secret} = client_auth(authorization, params)

      request = %{
        auth: auth,
        client_id: id,
        secret_ok: secret == s.client_secret,
        params: Map.delete(params, "client_secret")
      }

      s = count_hit(%{s | token_requests: s.token_requests ++ [request]}, :token)
      {entry, codes} = Map.pop(s.codes, params["code"])
      s = %{s | codes: codes}

      {status, resp, s} = token_response(s, params, entry, request)
      {{s.token_delay_ms, status, Jason.encode!(resp)}, s}
    end)
  end

  defp token_response(s, params, entry, request) do
    cond do
      request.client_id != s.client_id or not request.secret_ok ->
        {401, %{"error" => "invalid_client"}, s}

      params["grant_type"] != "authorization_code" ->
        {400, %{"error" => "unsupported_grant_type"}, s}

      entry == nil or params["redirect_uri"] != entry["redirect_uri"] ->
        {400, %{"error" => "invalid_grant"}, s}

      not pkce_ok?(entry, params["code_verifier"]) ->
        {400, %{"error" => "invalid_grant", "error_description" => "PKCE"}, s}

      true ->
        tokens = %{
          "access_token" => "fake-at-" <> random(),
          "refresh_token" => "fake-rt-" <> random(),
          "id_token" => id_token(s, entry)
        }

        resp =
          Map.merge(tokens, %{
            "token_type" => "Bearer",
            "expires_in" => 300,
            "refresh_expires_in" => 1800,
            "scope" => Map.get(entry, "scope", "openid")
          })

        {200, resp, %{s | issued: s.issued ++ [tokens]}}
    end
  end

  defp client_auth("Basic " <> b64, _params) do
    with {:ok, decoded} <- Base.decode64(b64),
         [id, secret] <- String.split(decoded, ":", parts: 2) do
      {:client_secret_basic, URI.decode_www_form(id), URI.decode_www_form(secret)}
    else
      _ -> {:none, nil, nil}
    end
  end

  defp client_auth(_authorization, %{"client_secret" => secret} = params),
    do: {:client_secret_post, params["client_id"], secret}

  defp client_auth(_authorization, params), do: {:none, params["client_id"], nil}

  defp pkce_ok?(entry, verifier) when is_binary(verifier) do
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
    entry["code_challenge_method"] == "S256" and entry["code_challenge"] == challenge
  end

  defp pkce_ok?(_entry, _verifier), do: false

  defp id_token(s, entry) do
    now = System.system_time(:second)

    claims =
      s.claims_fun.(%{
        "iss" => s.issuer,
        "sub" => "user-1",
        "aud" => s.client_id,
        "exp" => now + 300,
        "iat" => now,
        "nonce" => entry["nonce"],
        "email" => "alice@example.org",
        "name" => "Alice",
        "groups" => ["/mqtt-lens/dev"]
      })

    sign(s, claims)
  end

  defp sign(s, claims) do
    case s.signing do
      "none" ->
        segment(%{"alg" => "none", "typ" => "JWT"}) <> "." <> segment(claims) <> "."

      "HS" <> _ = alg ->
        jose_sign(JOSE.JWK.from_oct(s.client_secret), %{"alg" => alg, "typ" => "JWT"}, claims)

      "ES256" ->
        jose_sign(JOSE.JWK.from_key(s.ec_key), header("ES256", s.ec_kid), claims)

      :wrong_key ->
        other = :public_key.generate_key({:rsa, 2048, 65_537})
        jose_sign(JOSE.JWK.from_key(other), header("RS256", hd(s.kids)), claims)

      :tampered ->
        jwt = jose_sign(JOSE.JWK.from_key(s.key), header("RS256", hd(s.kids)), claims)
        [h, _payload, sig] = String.split(jwt, ".")
        Enum.join([h, segment(Map.put(claims, "sub", "admin")), sig], ".")

      alg when is_binary(alg) ->
        jose_sign(JOSE.JWK.from_key(s.key), header(alg, hd(s.kids)), claims)
    end
  end

  defp header(alg, kid), do: %{"alg" => alg, "kid" => kid, "typ" => "JWT"}

  defp jose_sign(jwk, header, claims) do
    {_, jwt} = jwk |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
    jwt
  end

  defp segment(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  @doc false
  def handle(state, path) do
    Agent.get_and_update(state, fn s ->
      what = classify(s.issuer, path)
      s = count_hit(s, what)
      {response(what, s), s}
    end)
  end

  defp count_hit(s, nil), do: s
  defp count_hit(s, what), do: %{s | hits: Map.update(s.hits, what, 1, &(&1 + 1))}

  defp classify(issuer, path) do
    base = URI.parse(issuer).path

    cond do
      path == base <> "/.well-known/openid-configuration" -> :discovery
      path == base <> "/jwks" -> :jwks
      true -> nil
    end
  end

  defp response(:discovery, %{available: false}), do: {503, "unavailable"}

  defp response(:discovery, s),
    do: {200, Jason.encode!(s.discovery_fun.(default_discovery(s.issuer)))}

  defp response(:jwks, s) do
    rsa = Enum.map(s.kids, &public_jwk(s.key, &1, s.rsa_jwk_alg))
    {200, Jason.encode!(%{"keys" => rsa ++ ec_jwks(s)})}
  end

  defp response(nil, _s), do: {404, "not found"}

  # RSAPrivateKey record: {:RSAPrivateKey, version, modulus, publicExponent, ...}
  defp public_jwk(key, kid, alg) do
    %{
      "kty" => "RSA",
      "kid" => kid,
      "use" => "sig",
      "alg" => alg,
      "n" => b64(elem(key, 2)),
      "e" => b64(elem(key, 3))
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp ec_jwks(%{ec_key: nil}), do: []

  defp ec_jwks(s) do
    {_, map} = s.ec_key |> JOSE.JWK.from_key() |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    [Map.merge(map, %{"kid" => s.ec_kid, "use" => "sig", "alg" => "ES256"})]
  end

  defp b64(int), do: int |> :binary.encode_unsigned() |> Base.url_encode64(padding: false)

  defmodule Router do
    @moduledoc false
    @behaviour Plug

    alias MqttLens.Auth.FakeProvider

    @impl true
    def init(state), do: state

    @impl true
    def call(conn, state) do
      if FakeProvider.token_path?(state, conn.method, conn.request_path),
        do: token(conn, state),
        else: other(conn, state)
    end

    defp token(conn, state) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      authorization = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
      {delay, status, json} = FakeProvider.handle_token(state, authorization, body)
      if delay > 0, do: Process.sleep(delay)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.put_resp_header("cache-control", "no-store")
      |> Plug.Conn.send_resp(status, json)
    end

    defp other(conn, state) do
      {status, body} = FakeProvider.handle(state, conn.request_path)

      content_type = if status == 200, do: "application/json", else: "text/plain"

      conn
      |> Plug.Conn.put_resp_content_type(content_type)
      |> Plug.Conn.send_resp(status, body)
    end
  end
end
