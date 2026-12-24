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
    * `put_jwks_answer/2` holds or changes the answers of `jwks_uri`
      (ml-y05.35.1.6).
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

  The userinfo side (ml-afc.8):

    * `<issuer>/protocol/openid-connect/userinfo` is off by default (404).
      `put_userinfo/2` turns it on and sets the responses
      (see `t:userinfo_response/0`). It gives 401 for a request that has no
      access token of `issued_tokens/1` in the `Authorization: Bearer` header.
    * `userinfo_requests/1` gives the userinfo requests.
    * `start_tls!/1` serves the same paths also on https, with a test CA.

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

  @typedoc """
  One userinfo response (a keyword list). `[]` is a good response: status 200,
  `application/json` and the default claims.

    * `:claims` - a function that gets the default userinfo claims (string
      keys: `sub`, `email`, `name`, `groups`) and returns the new ones.
    * `:status` - the HTTP status (default 200).
    * `:content_type` - the exact `content-type` value (default
      `"application/json"`; `nil` sends no `content-type`).
    * `:headers` - more response headers.
    * `:body` - the raw body in place of the JSON claims: a binary, a function
      that gets the access token of the request, or `:jwt` (the claims with
      `iss` and `aud`, signed as `put_signing/2` selects).
    * `:delay_ms` - wait before the answer.
    * `:close` - `true` closes the connection with no answer.
  """
  @type userinfo_response :: keyword()

  @realm_path "/realms/test"
  @token_path "/protocol/openid-connect/token"
  @userinfo_path "/protocol/openid-connect/userinfo"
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
             jwks_fun: & &1,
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
             issued: [],
             userinfo: nil,
             userinfo_requests: []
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
      "userinfo_endpoint" => issuer <> @userinfo_path,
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

  @doc """
  Hold or change the answers of `jwks_uri`. For each request the provider first
  counts the hit and makes the JWKS. Then `fun` gets the JSON body and returns
  the body to send. `fun` runs in the process of the request, so it can wait.
  """
  @spec put_jwks_answer(t(), (String.t() -> String.t())) :: :ok
  def put_jwks_answer(%__MODULE__{state: state}, fun) when is_function(fun, 1),
    do: Agent.update(state, &%{&1 | jwks_fun: fun})

  @doc "The number of requests to `:discovery`, `:jwks`, `:token` or `:userinfo`."
  @spec hits(t(), :discovery | :jwks | :token | :userinfo) :: non_neg_integer()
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

  @doc """
  Turn on the userinfo endpoint. `responses` is one response or a list of
  responses: the first request gets the first one, and so on. The last one
  stays for all more requests.
  """
  @spec put_userinfo(t(), userinfo_response() | [userinfo_response()]) :: :ok
  def put_userinfo(%__MODULE__{state: state}, responses) when is_list(responses) do
    responses =
      if responses == [] or Keyword.keyword?(responses), do: [responses], else: responses

    Agent.update(state, &%{&1 | userinfo: responses})
  end

  @doc """
  The userinfo requests, oldest first. Each is a map with `:method`,
  `:query` (the query string), `:scheme` and `:authorization` (the value of
  the header, or nil).
  """
  @spec userinfo_requests(t()) :: [map()]
  def userinfo_requests(%__MODULE__{state: state}), do: Agent.get(state, & &1.userinfo_requests)

  @doc """
  Serve the paths of the provider also on https, on a new port of 127.0.0.1.
  The certificate is good for the host name `localhost` only (not for
  `127.0.0.1`). It is from a new test CA that is not in the OS CA store.
  Gives the port and the CA certificate as PEM.
  """
  @spec start_tls!(t()) :: %{port: :inet.port_number(), ca_pem: binary()}
  def start_tls!(%__MODULE__{state: state}) do
    ec = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: ec, intermediates: [], peer: [{:extensions, [san]} | ec]},
        client_chain: %{root: ec, intermediates: [], peer: ec}
      })

    pid =
      start_supervised!(
        {Bandit,
         plug: {__MODULE__.Router, state},
         scheme: :https,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [
           transport_options: [cert: server[:cert], key: server[:key], log_level: :none]
         ]}
        |> Supervisor.child_spec(id: {__MODULE__, :tls_server, make_ref()})
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    entries = Enum.map(client[:cacerts], &{:Certificate, &1, :not_encrypted})
    %{port: port, ca_pem: :public_key.pem_encode(entries)}
  end

  @doc false
  def userinfo_path?(state, path),
    do: path == URI.parse(Agent.get(state, & &1.issuer)).path <> @userinfo_path

  @doc false
  # Returns the response as a map: delay_ms, close, status, headers, body.
  def handle_userinfo(state, request) do
    Agent.get_and_update(state, fn s ->
      s = count_hit(%{s | userinfo_requests: s.userinfo_requests ++ [request]}, :userinfo)
      token = bearer_token(request.authorization)

      cond do
        s.userinfo == nil ->
          {userinfo_reply(404, "text/plain; charset=utf-8", "not found"), s}

        not Enum.any?(s.issued, &(&1["access_token"] == token)) ->
          {userinfo_reply(401, "application/json", ~s({"error":"invalid_token"})), s}

        true ->
          {response, rest} = next_userinfo(s.userinfo)
          {userinfo_response(s, response, token), %{s | userinfo: rest}}
      end
    end)
  end

  defp next_userinfo([last]), do: {last, [last]}
  defp next_userinfo([response | rest]), do: {response, rest}

  defp bearer_token("Bearer " <> token), do: token
  defp bearer_token(_authorization), do: nil

  defp userinfo_reply(status, content_type, body) do
    headers = if content_type, do: [{"content-type", content_type}], else: []
    %{delay_ms: 0, close: false, status: status, headers: headers, body: body}
  end

  defp userinfo_response(s, response, token) do
    claims_fun = Keyword.get(response, :claims, & &1)

    claims =
      claims_fun.(%{
        "sub" => "user-1",
        "email" => "alice@example.org",
        "name" => "Alice",
        "groups" => ["/mqtt-lens/dev"]
      })

    body =
      case Keyword.get(response, :body) do
        nil -> Jason.encode!(claims)
        :jwt -> sign(s, Map.merge(claims, %{"iss" => s.issuer, "aud" => s.client_id}))
        fun when is_function(fun, 1) -> fun.(token)
        text when is_binary(text) -> text
      end

    content_type = Keyword.get(response, :content_type, "application/json")
    reply = userinfo_reply(Keyword.get(response, :status, 200), content_type, body)

    %{
      reply
      | delay_ms: Keyword.get(response, :delay_ms, 0),
        close: Keyword.get(response, :close, false),
        headers: reply.headers ++ Keyword.get(response, :headers, [])
    }
  end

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
    {{status, body}, fun} =
      Agent.get_and_update(state, fn s ->
        what = classify(s.issuer, path)
        s = count_hit(s, what)
        {{response(what, s), if(what == :jwks, do: s.jwks_fun, else: & &1)}, s}
      end)

    # Not in the Agent: the function can wait.
    {status, fun.(body)}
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
      cond do
        FakeProvider.token_path?(state, conn.method, conn.request_path) -> token(conn, state)
        FakeProvider.userinfo_path?(state, conn.request_path) -> userinfo(conn, state)
        true -> other(conn, state)
      end
    end

    defp userinfo(conn, state) do
      reply =
        FakeProvider.handle_userinfo(state, %{
          method: conn.method,
          query: conn.query_string,
          scheme: conn.scheme,
          authorization: conn |> Plug.Conn.get_req_header("authorization") |> List.first()
        })

      if reply.delay_ms > 0, do: Process.sleep(reply.delay_ms)

      # The connection process owns the socket: its end closes the connection.
      if reply.close, do: Process.exit(self(), :kill)

      reply.headers
      |> Enum.reduce(conn, fn {name, value}, acc ->
        Plug.Conn.put_resp_header(acc, name, value)
      end)
      |> Plug.Conn.send_resp(reply.status, reply.body)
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
