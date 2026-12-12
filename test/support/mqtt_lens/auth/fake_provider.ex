defmodule MqttLens.Auth.FakeProvider do
  @moduledoc """
  A local fake OIDC provider for the `MqttLens.Auth.Oidc` tests (ml-afc.4).

  It is a Plug on Bandit at `http://127.0.0.1:<random port>`. It serves:

    * `<issuer>/.well-known/openid-configuration` (the discovery document),
    * `<issuer>/jwks` (a JWKS with RSA test keys, made at start).

  The issuer is `http://127.0.0.1:<port>/realms/test`, so a worker for it
  needs `insecure_http_issuer: true`.

  The test controls the provider:

    * `put_discovery/2` changes the discovery document (a function that gets
      the default document and returns the new one, string keys).
    * `set_available/2` with `false` makes the discovery path return 503.
    * `put_kids/2` sets the `kid` values in the JWKS (key rotation).
    * `hits/2` gives the number of requests to a path (`:discovery` or
      `:jwks`).

  Call `start!/1` from the test process. It uses `start_supervised!/1`, so
  ExUnit stops the provider at the end of the test.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  defstruct [:issuer, :origin, :port, :state]

  @type t :: %__MODULE__{
          issuer: String.t(),
          origin: String.t(),
          port: :inet.port_number(),
          state: pid()
        }

  @realm_path "/realms/test"

  @doc """
  Start a fake provider. Options:

    * `:kids` - the initial `kid` values of the JWKS (default `["k1"]`).
    * `:available` - `false` makes discovery return 503 (default `true`).
  """
  @spec start!(keyword()) :: t()
  def start!(opts \\ []) do
    key = :public_key.generate_key({:rsa, 2048, 65_537})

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
             hits: %{}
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

    %__MODULE__{issuer: issuer, origin: origin, port: port, state: state}
  end

  @doc "The default discovery document of the provider (string keys)."
  @spec default_discovery(String.t()) :: map()
  def default_discovery(issuer) do
    %{
      "issuer" => issuer,
      "authorization_endpoint" => issuer <> "/protocol/openid-connect/auth",
      "token_endpoint" => issuer <> "/protocol/openid-connect/token",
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

  @doc "The number of requests to `:discovery` or `:jwks`."
  @spec hits(t(), :discovery | :jwks) :: non_neg_integer()
  def hits(%__MODULE__{state: state}, what),
    do: Agent.get(state, &Map.get(&1.hits, what, 0))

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

  defp response(:jwks, s),
    do: {200, Jason.encode!(%{"keys" => Enum.map(s.kids, &public_jwk(s.key, &1))})}

  defp response(nil, _s), do: {404, "not found"}

  # RSAPrivateKey record: {:RSAPrivateKey, version, modulus, publicExponent, ...}
  defp public_jwk(key, kid) do
    %{
      "kty" => "RSA",
      "kid" => kid,
      "use" => "sig",
      "alg" => "RS256",
      "n" => b64(elem(key, 2)),
      "e" => b64(elem(key, 3))
    }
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
      {status, body} = FakeProvider.handle(state, conn.request_path)

      content_type = if status == 200, do: "application/json", else: "text/plain"

      conn
      |> Plug.Conn.put_resp_content_type(content_type)
      |> Plug.Conn.send_resp(status, body)
    end
  end
end
