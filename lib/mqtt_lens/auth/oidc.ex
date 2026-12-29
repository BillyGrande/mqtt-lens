defmodule MqttLens.Auth.Oidc do
  @moduledoc """
  The OIDC provider worker (specs: features/oidc-login.md "Provider
  requirements", "Discovery at startup", "Token endpoint authentication";
  features/web-security.md form-action; architecture/supervision-tree.md).

  The worker reads the discovery document of the configured issuer with
  `oidcc`, checks it (`check_discovery/2`), and then loads the JWKS from
  `jwks_uri`. Every provider request uses `request_opts/1` (TLS with
  `verify_peer`, a CA store and a host name check).

  Decision D3 (owner, 2026-12-09):

    * Wrong discovery content stops the worker with
      `{:bad_discovery, reason}` (fail closed). The supervisor then stops the
      app.
    * Discovery that cannot be read does not stop the worker. The worker
      tries again with backoff. Until discovery passed the checks, the API
      gives `{:error, :not_ready}` and `/readyz` gives 503.

  A JWKS that cannot be read, or that is not a key set with a usable key, never
  stops the worker and never replaces the cached keys. At the first load the
  worker tries again with backoff.

  The checked data is in a protected ETS table that the worker owns. The
  table has the name of the worker. When the worker stops, the table and thus
  the form-action origins are gone.
  """
  use GenServer

  require Logger
  require Record

  Record.defrecordp(
    :provider_config,
    :oidcc_provider_configuration,
    Record.extract(:oidcc_provider_configuration,
      from_lib: "oidcc/include/oidcc_provider_configuration.hrl"
    )
  )

  Record.defrecordp(
    :token,
    :oidcc_token,
    Record.extract(:oidcc_token, from_lib: "oidcc/include/oidcc_token.hrl")
  )

  Record.defrecordp(
    :token_id,
    :oidcc_token_id,
    Record.extract(:oidcc_token_id, from_lib: "oidcc/include/oidcc_token.hrl")
  )

  Record.defrecordp(
    :token_access,
    :oidcc_token_access,
    Record.extract(:oidcc_token_access, from_lib: "oidcc/include/oidcc_token.hrl")
  )

  Record.defrecordp(
    :jose_jwk,
    Record.extract(:jose_jwk, from_lib: "jose/include/jose_jwk.hrl")
  )

  @endpoint_keys ~w(authorization_endpoint token_endpoint userinfo_endpoint jwks_uri end_session_endpoint)
  @required_endpoint_keys ~w(authorization_endpoint token_endpoint jwks_uri)
  @form_action_keys ~w(authorization_endpoint end_session_endpoint)

  # oidcc errors that are about the content of a document, not about the
  # transport. They stop the worker (D3). All other errors cause a retry.
  @content_errors [
    :invalid_issuer,
    :invalid_document,
    :missing_config_property,
    :invalid_config_property
  ]

  @jwks_refresh_interval_ms 60_000
  @default_backoff {1_000, 60_000}
  @request_timeout_ms 10_000
  # The time that the worker has to send its answer after a provider request.
  @call_margin_ms 1_500
  @host_pattern ~r/\A[A-Za-z0-9.\-:]+\z/

  # The ID token checks of features/oidc-login.md "Login flow" step 2.
  @allowed_algs ["RS256", "PS256", "ES256"]
  @max_skew_s 60

  # The limit of publish.send_window_minutes (features/publish.md, section 2).
  @max_window_minutes 60

  @type config :: %{
          required(:issuer) => String.t(),
          required(:insecure_http_issuer) => boolean(),
          optional(:request_timeout_ms) => pos_integer(),
          optional(atom()) => term()
        }
  @type auth_method :: :client_secret_basic | :client_secret_post
  @type check_error ::
          {:issuer_mismatch, term()}
          | :insecure_issuer
          | {:insecure_endpoint, String.t()}
          | {:missing_endpoint, String.t()}
          | {:unsupported_token_endpoint_auth_methods, term()}

  # -- API --------------------------------------------------------------------

  @doc """
  Start the worker. Options: `:name` (default `#{inspect(__MODULE__)}`),
  `:issuer`, `:insecure_http_issuer`, `:backoff` (`{min_ms, max_ms}`),
  `:clock` (0-arity function, monotonic milliseconds) and
  `:request_timeout_ms` (the limit of each provider request of the worker,
  discovery and JWKS; default #{@request_timeout_ms}). The limit of the call of
  `refresh_jwks_for_unknown_kid/2` comes from this value.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "True when discovery passed the checks and the JWKS is loaded."
  @spec ready?(atom()) :: boolean()
  def ready?(name \\ __MODULE__), do: match?({:ok, _}, lookup(name, :provider))

  @doc "The checked provider data: issuer, oidcc configuration, auth method, origins."
  @spec provider_configuration(atom()) :: {:ok, map()} | {:error, :not_ready}
  def provider_configuration(name \\ __MODULE__), do: lookup(name, :provider)

  @doc "The cached JWKS (a `JOSE.JWK` key set)."
  @spec jwks(atom()) :: {:ok, term()} | {:error, :not_ready}
  def jwks(name \\ __MODULE__), do: lookup(name, :jwks)

  @doc "The token endpoint authentication method that discovery selected."
  @spec token_endpoint_auth_method(atom()) :: {:ok, auth_method()} | {:error, :not_ready}
  def token_endpoint_auth_method(name) do
    with {:ok, provider} <- lookup(name, :provider),
         do: {:ok, provider.token_endpoint_auth_method}
  end

  @doc "The CSP form-action origins from the checked discovery document."
  @spec form_action_origins(atom()) :: {:ok, [String.t()]} | {:error, :not_ready}
  def form_action_origins(name \\ __MODULE__) do
    with {:ok, provider} <- lookup(name, :provider), do: {:ok, provider.form_action_origins}
  end

  @doc """
  Load the JWKS again because a token has an unknown `kid`. The worker loads
  the JWKS at most one time per minute, counted from the last load (the first
  load included). Inside that minute, or when the load fails, it gives the
  cached JWKS.

  The caller waits for one provider request of the worker and a margin. When the
  call fails, the caller does not exit. The result is then `:not_ready` when the
  worker is not there, else `:jwks_refresh_failed`. The `kid` does not go to the
  worker: a crash report of the worker shows the message of the call.
  """
  @spec refresh_jwks_for_unknown_kid(atom(), String.t()) ::
          {:ok, term()} | {:error, :not_ready | :jwks_refresh_failed}
  def refresh_jwks_for_unknown_kid(name, _kid) do
    with {:ok, _provider} <- lookup(name, :provider),
         {:ok, limit} <- lookup(name, :refresh_call_timeout_ms),
         do: call_refresh(name, limit)
  end

  # The exit reason holds the call: do not log it.
  defp call_refresh(name, limit) do
    GenServer.call(name, :refresh_jwks, limit)
  catch
    :exit, _reason ->
      if Process.whereis(name),
        do: {:error, :jwks_refresh_failed},
        else: {:error, :not_ready}
  end

  @doc """
  Check a discovery document (string keys) against the config. Pure, no
  network.
  """
  @spec check_discovery(map(), config()) ::
          {:ok, %{token_endpoint_auth_method: auth_method(), form_action_origins: [String.t()]}}
          | {:error, check_error()}
  def check_discovery(doc, config) when is_map(doc) do
    with :ok <- check_issuer(config),
         :ok <- check_issuer_match(doc, config),
         :ok <- check_endpoints(doc, config),
         {:ok, method} <- select_auth_method(doc) do
      {:ok, %{token_endpoint_auth_method: method, form_action_origins: origins(doc, config)}}
    end
  end

  @doc """
  The oidcc request options: TLS with `verify_peer`, the OS CA store and a
  host name check that accepts wildcard certificates. For the http exception
  (`insecure_http_issuer`) `httpc` does not use the TLS options.
  """
  @spec request_opts(config()) :: map()
  def request_opts(config) do
    %{
      timeout: Map.get(config, :request_timeout_ms, @request_timeout_ms),
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    }
  end

  @doc """
  The URL of the `authorization_endpoint` of the checked discovery with the
  query of the login redirect (features/oidc-login.md "Login flow" step 1).
  `flow` is a flow of `MqttLens.Auth.Flows`, `config` the map of
  `MqttLens.Config.Oidc.load!/2`. `max_age` (seconds) is a parameter of the
  query only when it is not `nil` (features/publish.md, P7.8).
  """
  @spec authorization_url(atom(), map(), map(), pos_integer() | nil) ::
          {:ok, String.t()} | {:error, :not_ready}
  def authorization_url(name, flow, config, max_age \\ nil) do
    with {:ok, provider} <- lookup(name, :provider) do
      query =
        URI.encode_query(
          [
            {"response_type", "code"},
            {"client_id", config.client_id},
            {"redirect_uri", config.redirect_uri},
            {"scope", Enum.join(config.scopes, " ")},
            {"state", flow.state},
            {"nonce", flow.nonce},
            {"code_challenge", pkce_challenge(flow.pkce_verifier)},
            {"code_challenge_method", "S256"}
          ] ++ max_age_params(max_age)
        )

      uri = URI.parse(provider_config(provider.configuration, :authorization_endpoint))
      query = Enum.join(Enum.reject([uri.query, query], &is_nil/1), "&")
      {:ok, URI.to_string(%{uri | query: query})}
    end
  end

  @doc """
  The URL of RP-initiated logout (features/oidc-login.md "Login flow" step 3):
  the `end_session_endpoint` of the checked discovery with `id_token_hint` and
  `post_logout_redirect_uri`. The latter is `<app base URL>/auth/logged-out`,
  derived from the `redirect_uri` of `config` (decision D7). The URL has the ID
  token: do not log it.
  """
  @spec end_session_url(atom(), String.t(), map()) ::
          {:ok, String.t()} | {:error, :not_ready | :no_end_session_endpoint}
  def end_session_url(name, id_token, config) do
    with {:ok, provider} <- lookup(name, :provider),
         endpoint when is_binary(endpoint) <-
           provider_config(provider.configuration, :end_session_endpoint) do
      post_logout_uri =
        String.replace_suffix(config.redirect_uri, "/auth/callback", "/auth/logged-out")

      query =
        URI.encode_query([
          {"id_token_hint", id_token},
          {"post_logout_redirect_uri", post_logout_uri}
        ])

      uri = URI.parse(endpoint)
      query = Enum.join(Enum.reject([uri.query, query], &is_nil/1), "&")
      {:ok, URI.to_string(%{uri | query: query})}
    else
      :undefined -> {:error, :no_end_session_endpoint}
      {:error, :not_ready} -> {:error, :not_ready}
    end
  end

  @doc """
  Send the authorization `code` to the `token_endpoint` (oidcc, the selected
  token endpoint authentication method, the PKCE verifier of the flow, the
  `redirect_uri` of the config, a 10 s timeout) and check the ID token.

  With `groups_source = "userinfo"` it then calls `userinfo_endpoint` one time
  with the access token. The result then also has `:group_claims`: only the
  `groups_claim` of the userinfo response (an empty map when it has none).

  The result has only checked claims (string keys) and the compact ID token,
  never the access token or the refresh token. An error reason is an atom, or
  `{:userinfo, atom}` for the userinfo step: it never holds a token, a claim
  value or a code.
  """
  @spec exchange_code(atom(), term(), map(), map()) ::
          {:ok,
           %{
             required(:claims) => map(),
             required(:id_token) => binary(),
             optional(:group_claims) => map()
           }}
          | {:error, atom() | {:userinfo, atom()}}
  def exchange_code(name, code, flow, config) do
    with {:ok, provider} <- lookup(name, :provider),
         {:ok, jwks} <- lookup(name, :jwks),
         :ok <- check_code(code),
         {:ok, id_token, claims, access} <- retrieve(name, provider, jwks, code, flow, config),
         :ok <- check_alg(id_token),
         :ok <- check_claims(claims, flow, config) do
      add_group_claims(%{claims: claims, id_token: id_token}, provider, access, config)
    end
  end

  @doc """
  The groups of the `groups_claim` value (features/oidc-login.md "Group
  claim values"): a list of strings or one string gives groups. Each other
  value (a number, a map, a list with a non-string item, no claim) gives no
  groups.
  """
  @spec groups(map(), String.t()) :: [String.t()]
  def groups(claims, groups_claim) do
    case Map.get(claims, groups_claim) do
      group when is_binary(group) -> [group]
      list when is_list(list) -> if Enum.all?(list, &is_binary/1), do: list, else: []
      _other -> []
    end
  end

  defp max_age_params(nil), do: []
  defp max_age_params(seconds), do: [{"max_age", Integer.to_string(seconds)}]

  # auth_time is in seconds. A time that is too far in the future is not true.
  defp fresh_window_ms(%{"auth_time" => auth_time}, window_ms, now_ms)
       when is_integer(auth_time) and auth_time * 1_000 - now_ms <= @max_skew_s * 1_000 do
    (auth_time * 1_000 + window_ms - now_ms) |> max(0) |> min(window_ms)
  end

  defp fresh_window_ms(_claims, _window_ms, _now_ms), do: 0

  defp pkce_challenge(verifier),
    do: :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

  defp check_code(code) when is_binary(code) and code != "", do: :ok
  defp check_code(_code), do: {:error, :missing_code}

  defp retrieve(name, provider, jwks, code, flow, config) do
    # Only the algs of the allow list that discovery also lists. HS* and
    # none are never in the list, so oidcc adds no client secret key.
    algs =
      Enum.filter(
        provider_config(provider.configuration, :id_token_signing_alg_values_supported),
        &(&1 in @allowed_algs)
      )

    # The app always sends a PKCE verifier (S256), also when discovery does
    # not list code_challenge_methods_supported.
    configuration =
      provider_config(provider.configuration,
        id_token_signing_alg_values_supported: algs,
        code_challenge_methods_supported: ["S256"]
      )

    context =
      :oidcc_client_context.from_manual(
        configuration,
        jwks,
        config.client_id,
        config.client_secret.()
      )

    # An unknown kid loads the JWKS again (at most one time per minute).
    refresh_jwks = fn _jwks, kid ->
      refresh_jwks_for_unknown_kid(name, kid)
    end

    opts = %{
      redirect_uri: config.redirect_uri,
      nonce: flow.nonce,
      pkce_verifier: flow.pkce_verifier,
      require_pkce: true,
      preferred_auth_methods: [provider.token_endpoint_auth_method],
      request_opts: request_opts(config),
      refresh_jwks: refresh_jwks
    }

    case :oidcc_token.retrieve(code, context, opts) do
      {:ok, token(id: token_id(token: id_token, claims: claims), access: access)} ->
        {:ok, id_token, claims, access}

      result ->
        {:error, reason_name(result)}
    end
  end

  # An oidcc error can hold the claims or the token response. Keep only its
  # name: an atom, or the first atom of a tuple. Each other result (for
  # example a token response with no ID token) gives :token_error.
  defp reason_name({:error, reason}) when is_atom(reason), do: reason

  # A guard that raises is false.
  defp reason_name({:error, reason}) when is_atom(elem(reason, 0)), do: elem(reason, 0)

  defp reason_name(_result), do: :token_error

  # oidcc gets only the algs of the allow list. This check is a second guard.
  defp check_alg(id_token) do
    alg = id_token |> JOSE.JWS.peek_protected() |> Jason.decode!() |> Map.get("alg")
    if alg in @allowed_algs, do: :ok, else: {:error, :alg_not_allowed}
  end

  # oidcc does most of these checks too. The app does them again with the
  # values of the spec (exact issuer, 60 s skew, iat in the future).
  defp check_claims(claims, flow, config) do
    now = System.system_time(:second)

    checks = [
      bad_iss: claims["iss"] == config.issuer,
      bad_aud: config.client_id in List.wrap(claims["aud"]),
      bad_azp: Map.get(claims, "azp", config.client_id) == config.client_id,
      bad_exp: is_integer(claims["exp"]) and claims["exp"] + @max_skew_s >= now,
      bad_iat: is_integer(claims["iat"]) and claims["iat"] - @max_skew_s <= now,
      bad_nonce:
        is_binary(claims["nonce"]) and Plug.Crypto.secure_compare(claims["nonce"], flow.nonce)
    ]

    case Enum.find(checks, fn {_reason, ok?} -> not ok? end) do
      nil -> :ok
      {reason, false} -> {:error, reason}
    end
  end

  # -- userinfo ---------------------------------------------------------------

  defp add_group_claims(result, provider, access, %{groups_source: "userinfo"} = config) do
    case userinfo(provider, access, result.claims["sub"], config) do
      {:ok, userinfo} ->
        {:ok, Map.put(result, :group_claims, Map.take(userinfo, [config.groups_claim]))}

      {:error, reason} ->
        {:error, {:userinfo, reason}}
    end
  end

  defp add_group_claims(result, _provider, _access, %{groups_source: "id_token"}),
    do: {:ok, result}

  # Fails closed with no userinfo_endpoint or no access token.
  defp userinfo(provider, access, sub, config) do
    case {provider_config(provider.configuration, :userinfo_endpoint), access} do
      {url, token_access(token: access_token)}
      when is_binary(url) and is_binary(access_token) ->
        url |> get_userinfo(access_token, config) |> read_userinfo(sub)

      _other ->
        {:error, :userinfo_unavailable}
    end
  end

  # Not oidcc_userinfo: it accepts 201, application/jwt and each `+json` type,
  # sends the request again after a dpop-nonce header, follows claim
  # references and raises for JSON that is not a map. This is one GET with the
  # TLS options of request_opts/1 and:
  #
  #   * no redirect (autoredirect) and no second try after a 503 (autoretry),
  #   * socket_opts: a new connection, so httpc does not send the request
  #     again when a kept connection closes,
  #   * one deadline for the full call (the `after` clause).
  #
  # The result and the request hold the access token: do not log them.
  defp get_userinfo(url, access_token, config) do
    %{ssl: ssl, timeout: timeout} = request_opts(config)

    headers = [
      {~c"authorization", ~c"Bearer " ++ :binary.bin_to_list(access_token)},
      {~c"accept", ~c"application/json"}
    ]

    http_options = [ssl: ssl, connect_timeout: timeout, autoredirect: false, autoretry: 0]
    options = [sync: false, body_format: :binary, socket_opts: [nodelay: true]]

    with {:ok, ref} <- :httpc.request(:get, {url, headers}, http_options, options) do
      receive do
        {:http, {^ref, response}} -> response
      after
        timeout ->
          :ok = :httpc.cancel_request(ref)
          {:error, :timeout}
      end
    end
  end

  # Only status 200, one JSON content type, a JSON object and the sub of the
  # ID token.
  defp read_userinfo({{_version, 200, _phrase}, headers, body}, sub) do
    with :ok <- check_content_type(headers),
         {:ok, %{} = userinfo} <- Jason.decode(body),
         %{"sub" => ^sub} when is_binary(sub) <- userinfo do
      {:ok, userinfo}
    else
      {:error, :userinfo_content_type} = error -> error
      %{} -> {:error, :userinfo_sub}
      _not_an_object -> {:error, :userinfo_body}
    end
  end

  defp read_userinfo({:error, _reason}, _sub), do: {:error, :userinfo_request}
  defp read_userinfo(_response, _sub), do: {:error, :userinfo_status}

  # Exactly application/json, with or without parameters.
  defp check_content_type(headers) do
    with [value] <- for({~c"content-type", value} <- headers, do: List.to_string(value)),
         [type | _parameters] = String.split(value, ";"),
         "application/json" <- type |> String.trim() |> String.downcase() do
      :ok
    else
      _other -> {:error, :userinfo_content_type}
    end
  end

  # -- send window ------------------------------------------------------------

  @doc """
  The length of the send window of a session that starts now, in milliseconds
  (features/publish.md, P7.1 and P7.8). `0` is a closed window.

  `claims` are the checked claims of the ID token, `publish` is the app env value
  `:publish`, `now_ms` is the Unix time. Only `enabled: true` gives a window.
  Only `require_fresh_login: false` turns the check of `auth_time` off. With the
  check, the window ends at `auth_time` plus the window at the latest.
  """
  @spec send_window_ms(map(), term(), integer()) :: non_neg_integer()
  def send_window_ms(claims, publish, now_ms \\ System.system_time(:millisecond))

  def send_window_ms(claims, %{enabled: true, send_window_minutes: minutes} = publish, now_ms)
      when minutes in 1..@max_window_minutes do
    window_ms = minutes * 60_000

    case publish do
      %{require_fresh_login: false} -> window_ms
      _other -> fresh_window_ms(claims, window_ms, now_ms)
    end
  end

  def send_window_ms(_claims, _publish, _now_ms), do: 0

  # -- worker -----------------------------------------------------------------

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    config = %{
      issuer: Keyword.fetch!(opts, :issuer),
      insecure_http_issuer: Keyword.get(opts, :insecure_http_issuer, false) == true,
      request_timeout_ms: Keyword.get(opts, :request_timeout_ms, @request_timeout_ms)
    }

    case check_issuer(config) do
      :ok ->
        Process.flag(:trap_exit, true)
        {min_ms, max_ms} = Keyword.get(opts, :backoff, @default_backoff)

        state = %{
          table: :ets.new(name, [:named_table, :protected, read_concurrency: true]),
          config: config,
          delay: min_ms,
          max_delay: max_ms,
          clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
          jwks_uri: nil,
          jwks: nil,
          jwks_fetched_at: nil
        }

        call_timeout_ms = config.request_timeout_ms + @call_margin_ms
        true = :ets.insert(state.table, {:refresh_call_timeout_ms, call_timeout_ms})

        {:ok, state, {:continue, :load}}

      {:error, reason} ->
        {:stop, bad_discovery(config, reason)}
    end
  end

  @impl true
  def handle_continue(:load, state), do: load(state)

  @impl true
  def handle_info(:load, state), do: load(state)

  @impl true
  def handle_call(:refresh_jwks, _from, state) do
    now = state.clock.()
    due? = now - state.jwks_fetched_at >= @jwks_refresh_interval_ms
    state = if due?, do: %{state | jwks_fetched_at: now}, else: state

    with true <- due?,
         {:ok, jwks} <- fetch_jwks(state.jwks_uri, state.config) do
      true = :ets.insert(state.table, {:jwks, jwks})
      {:reply, {:ok, jwks}, %{state | jwks: jwks}}
    else
      _ -> {:reply, {:ok, state.jwks}, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    :ets.delete(state.table)
    :ok
  end

  defp load(state) do
    case discover(state.config) do
      {:ok, provider, jwks_uri, jwks} ->
        # The time of the JWKS load. It is there before ready?/1 gives true.
        loaded_at = state.clock.()
        true = :ets.insert(state.table, [{:jwks, jwks}, {:provider, provider}])
        Logger.info("OIDC discovery of #{state.config.issuer} passed the checks")

        {:noreply, %{state | jwks_uri: jwks_uri, jwks: jwks, jwks_fetched_at: loaded_at}}

      {:error, {:bad, reason}} ->
        {:stop, bad_discovery(state.config, reason), state}

      {:error, {:retry, reason}} ->
        Logger.warning(
          "OIDC discovery of #{state.config.issuer} cannot be read, " <>
            "next try in #{state.delay} ms: #{inspect(reason)}"
        )

        Process.send_after(self(), :load, state.delay)
        {:noreply, %{state | delay: min(state.delay * 2, state.max_delay)}}
    end
  end

  defp discover(config) do
    # The quirks give the decision to check_discovery/2: it is stricter than
    # oidcc (https for each endpoint, exact issuer) and gives clear reasons.
    opts = %{
      request_opts: request_opts(config),
      quirks: %{allow_unsafe_http: true, allow_issuer_mismatch: true}
    }

    with {:ok, {configuration, _expiry, doc}} <-
           config.issuer
           |> :oidcc_provider_configuration.load_configuration_raw(opts)
           |> classify(),
         {:ok, checked} <- doc |> check_discovery(config) |> as_bad(),
         {:ok, jwks} <- fetch_jwks(doc["jwks_uri"], config) do
      provider =
        Map.merge(checked, %{issuer: config.issuer, configuration: configuration})

      {:ok, provider, doc["jwks_uri"], jwks}
    end
  end

  # The reason of each error is an atom with no content of the document: load/1
  # logs it. A failed JWKS load is always a retry, also for a document that
  # would stop the worker as a discovery document.
  defp fetch_jwks(jwks_uri, config) do
    with {:ok, {jwks, _expiry}} <- load_jwks(jwks_uri, config),
         {:ok, key_set} <- usable_key_set(jwks) do
      {:ok, key_set}
    else
      {:error, _reason} = error -> {:error, {:retry, reason_name(error)}}
    end
  end

  # jose raises for some documents. The exception and the stacktrace can hold the
  # document: do not log them.
  defp load_jwks(jwks_uri, config) do
    :oidcc_provider_configuration.load_jwks(jwks_uri, %{request_opts: request_opts(config)})
  catch
    _kind, _reason -> {:error, :invalid_jwks}
  end

  # A JWK Set (RFC 7517, section 5) with only its usable keys: jose gives an
  # error value, not a key, for an item that it does not know. A bare JWK, an
  # array and a set with no usable key are not a key set.
  defp usable_key_set(jose_jwk(keys: {module, keys}) = jwks) do
    case Enum.filter(keys, &match?(jose_jwk(keys: :undefined, kty: {_, _}), &1)) do
      [] -> {:error, :not_a_key_set}
      usable -> {:ok, jose_jwk(jwks, keys: {module, usable})}
    end
  end

  defp usable_key_set(_jwks), do: {:error, :not_a_key_set}

  defp classify({:ok, _} = ok), do: ok
  defp classify({:error, reason}), do: {:error, {error_kind(reason), reason}}

  defp error_kind(reason),
    do: if(match?({tag, _} when tag in @content_errors, reason), do: :bad, else: :retry)

  defp as_bad({:error, reason}), do: {:error, {:bad, reason}}
  defp as_bad(ok), do: ok

  defp bad_discovery(config, reason) do
    Logger.error(
      "OIDC discovery of #{config.issuer} failed the checks, the provider worker stops: " <>
        inspect(reason)
    )

    {:bad_discovery, reason}
  end

  defp lookup(name, key) do
    case :ets.lookup(name, key) do
      [{^key, value}] -> {:ok, value}
      [] -> {:error, :not_ready}
    end
  rescue
    ArgumentError -> {:error, :not_ready}
  end

  # -- checks -----------------------------------------------------------------

  defp check_issuer(%{issuer: issuer, insecure_http_issuer: insecure?}) do
    case URI.parse(issuer).scheme do
      "https" -> :ok
      "http" when insecure? -> :ok
      _ -> {:error, :insecure_issuer}
    end
  end

  defp check_issuer_match(doc, %{issuer: issuer}) do
    if doc["issuer"] == issuer, do: :ok, else: {:error, {:issuer_mismatch, doc["issuer"]}}
  end

  defp check_endpoints(doc, config) do
    # check_issuer/1 passed: an http issuer implies insecure_http_issuer = true.
    schemes = if URI.parse(config.issuer).scheme == "http", do: ~w(https http), else: ~w(https)

    Enum.find_value(@endpoint_keys, :ok, &check_endpoint(doc, &1, schemes))
  end

  # nil when the endpoint is good or optional and absent, else the error.
  defp check_endpoint(doc, key, schemes) do
    case Map.fetch(doc, key) do
      {:ok, url} -> check_url(key, url, schemes)
      :error -> if key in @required_endpoint_keys, do: {:error, {:missing_endpoint, key}}
    end
  end

  defp check_url(key, url, schemes) do
    uri = is_binary(url) && URI.parse(url)

    if uri && uri.scheme in schemes && is_binary(uri.host) && uri.host =~ @host_pattern,
      do: nil,
      else: {:error, {:insecure_endpoint, key}}
  end

  # "Token endpoint authentication", rules 1 to 3. No list means the default
  # of RFC 8414: client_secret_basic.
  defp select_auth_method(doc) do
    methods = Map.get(doc, "token_endpoint_auth_methods_supported", ["client_secret_basic"])

    cond do
      "client_secret_basic" in methods -> {:ok, :client_secret_basic}
      "client_secret_post" in methods -> {:ok, :client_secret_post}
      true -> {:error, {:unsupported_token_endpoint_auth_methods, methods}}
    end
  end

  defp origins(doc, config) do
    [config.issuer | Enum.map(@form_action_keys, &doc[&1])]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&origin/1)
    |> Enum.uniq()
  end

  defp origin(url) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(url)
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    if port == URI.default_port(scheme),
      do: "#{scheme}://#{host}",
      else: "#{scheme}://#{host}:#{port}"
  end
end
