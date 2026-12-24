defmodule MqttLens.Auth.OidcLoginTest do
  @moduledoc """
  The login side of `MqttLens.Auth.Oidc` (ml-afc.7): the code exchange, the
  ID token checks and the group claim values.

  Specs: features/oidc-login.md ("Login flow" step 2, "Group claim values",
  "Token endpoint authentication"), architecture/testing.md (Auth row).

  The API that these tests use (new in ml-afc.7):

    * `exchange_code(name, code, flow, config)`:
        - `name` is the name of a running provider worker (`start_link/1`).
        - `flow` is the flow map of `MqttLens.Auth.Flows`
          (`%{state:, nonce:, pkce_verifier:}`).
        - `config` is the map of `MqttLens.Config.Oidc.load!/2`.
      It sends the code to the `token_endpoint` of the checked discovery with
      oidcc (the selected token endpoint authentication method, the PKCE
      verifier, the `redirect_uri` of the config, a 10 s timeout). Then it
      checks the ID token. It gives `{:ok, %{claims: map(), id_token:
      binary()}}` (the checked claims with string keys and the compact ID
      token) or `{:error, reason}`. The result holds no access token and no
      refresh token. With no ready worker it gives `{:error, :not_ready}`
      and sends no request.
    * `groups(claims, groups_claim)` (pure): the groups of the claim value.

  Each ID token check of the spec has its own test, also when oidcc does the
  check. For the alg tests, the discovery document lists the bad alg, so the
  app must refuse it with its own allow list {RS256, PS256, ES256}.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir

  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @skew_inside 30
  @skew_outside 120

  # The limit of the wait for a ready worker. The wait ends at once when the
  # worker is ready. The limit is less than the request timeout of the app
  # (10 s), so a test still fails when a provider request hangs.
  @wait_ms 9_000
  @warm_up_ms 60_000

  # -- helpers --------------------------------------------------------------

  # The first discovery loads many modules while Mix compiles the other test
  # files, and that is slow under load (ml-k5y). See `MqttLens.Auth.OidcTest`.
  setup_all do
    fp = FakeProvider.start!()
    start_supervised!({Oidc, name: __MODULE__, issuer: fp.issuer, insecure_http_issuer: true})
    :ok = wait_until(fn -> Oidc.ready?(__MODULE__) end, @warm_up_ms)
  end

  setup %{test: test} do
    %{name: test}
  end

  defp start_provider(ctx, opts \\ []) do
    {discovery_fun, fp_opts} = Keyword.pop(opts, :discovery, & &1)
    fp = FakeProvider.start!(fp_opts)
    FakeProvider.put_discovery(fp, discovery_fun)

    start_supervised!({Oidc, name: ctx.name, issuer: fp.issuer, insecure_http_issuer: true})
    :ok = wait_until(fn -> Oidc.ready?(ctx.name) end)

    {fp, oidc_config(ctx, fp)}
  end

  defp oidc_config(ctx, fp, extra \\ %{}) do
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, fp.client_secret <> "\n")

    table =
      Map.merge(
        %{
          "issuer" => fp.issuer,
          "insecure_http_issuer" => true,
          "client_id" => fp.client_id,
          "client_secret_file" => secret_file,
          "scopes" => ["openid", "groups"]
        },
        extra
      )

    OidcConfig.load!(%{"oidc" => table}, @endpoint_url)
  end

  defp new_flow do
    %{state: random(), nonce: random(), pkce_verifier: random()}
  end

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp challenge(verifier),
    do: :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)

  # The browser step: the provider gets the parameters of the redirect.
  defp authorize(fp, flow, config) do
    FakeProvider.authorize(fp, %{
      "response_type" => "code",
      "client_id" => config.client_id,
      "redirect_uri" => config.redirect_uri,
      "scope" => Enum.join(config.scopes, " "),
      "state" => flow.state,
      "nonce" => flow.nonce,
      "code_challenge" => challenge(flow.pkce_verifier),
      "code_challenge_method" => "S256"
    })
  end

  defp login(ctx, fp, config, flow \\ new_flow()) do
    code = authorize(fp, flow, config)
    Oidc.exchange_code(ctx.name, code, flow, config)
  end

  defp assert_refused(result) do
    assert {:error, _reason} = result, "expected the ID token to be refused: #{inspect(result)}"
  end

  defp assert_accepted(result) do
    assert {:ok, %{claims: claims, id_token: id_token}} = result
    assert is_map(claims) and is_binary(id_token)
    claims
  end

  defp with_algs(algs), do: &Map.put(&1, "id_token_signing_alg_values_supported", algs)

  defp now, do: System.system_time(:second)

  defp wait_until(fun, timeout \\ @wait_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        :timeout

      true ->
        Process.sleep(10)
        do_wait_until(fun, deadline)
    end
  end

  # -- the good path ----------------------------------------------------------

  describe "exchange_code/4: a good ID token" do
    test "gives the checked claims and the compact ID token", ctx do
      {fp, config} = start_provider(ctx)

      result = login(ctx, fp, config)
      claims = assert_accepted(result)

      assert claims["sub"] == "user-1"
      assert claims["email"] == "alice@example.org"
      assert claims["name"] == "Alice"
      assert claims["groups"] == ["/mqtt-lens/dev"]

      assert [%{"id_token" => issued}] = FakeProvider.issued_tokens(fp)
      assert {:ok, %{id_token: ^issued}} = result
    end

    test "the result holds the issued ID token, and no access or refresh token (criterion 9)",
         ctx do
      {fp, config} = start_provider(ctx)

      result = login(ctx, fp, config)
      assert {:ok, %{id_token: id_token} = ok} = result

      assert [tokens] = FakeProvider.issued_tokens(fp)
      assert id_token == tokens["id_token"]
      assert Map.keys(ok) |> Enum.sort() == [:claims, :id_token]

      dump = :erlang.term_to_binary(result)
      refute :binary.match(dump, tokens["access_token"]) != :nomatch, "access token in result"
      refute :binary.match(dump, tokens["refresh_token"]) != :nomatch, "refresh token in result"
    end

    test "gives {:error, :not_ready} when no worker runs, and sends no request", ctx do
      fp = FakeProvider.start!()
      config = oidc_config(ctx, fp)
      flow = new_flow()
      code = authorize(fp, flow, config)

      assert Oidc.exchange_code(:no_such_oidc_worker, code, flow, config) == {:error, :not_ready}
      assert FakeProvider.hits(fp, :token) == 0
    end
  end

  # -- criterion 4: the code exchange -----------------------------------------

  describe "exchange_code/4: the token request (criterion 4)" do
    test "goes to the token_endpoint with the code, the PKCE verifier and the redirect_uri",
         ctx do
      {fp, config} = start_provider(ctx)
      flow = new_flow()
      code = authorize(fp, flow, config)

      assert {:ok, _} = Oidc.exchange_code(ctx.name, code, flow, config)

      assert [request] = FakeProvider.token_requests(fp)
      assert request.params["grant_type"] == "authorization_code"
      assert request.params["code"] == code
      assert request.params["code_verifier"] == flow.pkce_verifier
      assert request.params["redirect_uri"] == "https://mqtt-lens.example.org/auth/callback"
    end

    test "uses client_secret_basic when discovery lists it", ctx do
      {fp, config} = start_provider(ctx)

      assert {:ok, _} = login(ctx, fp, config)

      assert [request] = FakeProvider.token_requests(fp)
      assert request.auth == :client_secret_basic
      assert request.client_id == fp.client_id
      assert request.secret_ok
    end

    test "uses client_secret_basic when discovery has no method list", ctx do
      {fp, config} =
        start_provider(ctx, discovery: &Map.delete(&1, "token_endpoint_auth_methods_supported"))

      assert {:ok, _} = login(ctx, fp, config)
      assert [%{auth: :client_secret_basic, secret_ok: true}] = FakeProvider.token_requests(fp)
    end

    test "uses client_secret_post when discovery lists only client_secret_post", ctx do
      {fp, config} =
        start_provider(ctx,
          discovery:
            &Map.put(&1, "token_endpoint_auth_methods_supported", [
              "client_secret_post",
              "private_key_jwt"
            ])
        )

      assert {:ok, _} = login(ctx, fp, config)

      assert [request] = FakeProvider.token_requests(fp)
      assert request.auth == :client_secret_post
      assert request.client_id == fp.client_id
      assert request.secret_ok
    end

    test "a wrong PKCE verifier is refused by the provider and gives an error", ctx do
      {fp, config} = start_provider(ctx)
      flow = new_flow()
      code = authorize(fp, flow, config)

      assert {:error, _} =
               Oidc.exchange_code(ctx.name, code, %{flow | pkce_verifier: random()}, config)
    end

    test "a code is good one time only", ctx do
      {fp, config} = start_provider(ctx)
      flow = new_flow()
      code = authorize(fp, flow, config)

      assert {:ok, _} = Oidc.exchange_code(ctx.name, code, flow, config)
      assert {:error, _} = Oidc.exchange_code(ctx.name, code, flow, config)
    end

    test "a token endpoint that answers in 2 s is accepted", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_token_delay(fp, 2_000)

      assert {:ok, _} = login(ctx, fp, config)
    end

    @tag timeout: 60_000
    test "the request has a 10 s timeout", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_token_delay(fp, 20_000)

      t0 = System.monotonic_time(:millisecond)
      assert {:error, _} = login(ctx, fp, config)
      elapsed = System.monotonic_time(:millisecond) - t0

      assert elapsed >= 9_000, "the request stopped after #{elapsed} ms, before 10 s"
      assert elapsed < 15_000, "the request stopped after #{elapsed} ms, not near 10 s"
    end
  end

  # -- criterion 5: the ID token checks ---------------------------------------

  describe "exchange_code/4: signature (criterion 5)" do
    test "a signature from a key that is not in the JWKS is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_signing(fp, :wrong_key)

      assert_refused(login(ctx, fp, config))
    end

    test "a changed payload with the old signature is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_signing(fp, :tampered)

      assert_refused(login(ctx, fp, config))
    end
  end

  describe "exchange_code/4: alg (criterion 5)" do
    test "alg none is refused, also when discovery lists it", ctx do
      {fp, config} = start_provider(ctx, discovery: with_algs(["RS256", "none"]))
      FakeProvider.put_signing(fp, "none")

      assert_refused(login(ctx, fp, config))
    end

    for alg <- ["HS256", "HS384", "HS512"] do
      test "#{alg} (HMAC with the client secret) is refused, also when discovery lists it",
           ctx do
        {fp, config} = start_provider(ctx, discovery: with_algs(["RS256", unquote(alg)]))
        FakeProvider.put_signing(fp, unquote(alg))

        assert_refused(login(ctx, fp, config))
      end
    end

    for alg <- ["RS384", "RS512"] do
      test "#{alg} (not in the allow list) is refused, also when discovery lists it", ctx do
        {fp, config} =
          start_provider(ctx, discovery: with_algs(["RS256", unquote(alg)]), rsa_jwk_alg: nil)

        FakeProvider.put_signing(fp, unquote(alg))

        assert_refused(login(ctx, fp, config))
      end
    end

    test "RS256 is accepted", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_signing(fp, "RS256")

      assert_accepted(login(ctx, fp, config))
    end

    test "PS256 is accepted", ctx do
      {fp, config} =
        start_provider(ctx, discovery: with_algs(["RS256", "PS256"]), rsa_jwk_alg: nil)

      FakeProvider.put_signing(fp, "PS256")

      assert_accepted(login(ctx, fp, config))
    end

    test "ES256 is accepted", ctx do
      {fp, config} =
        start_provider(ctx, discovery: with_algs(["RS256", "ES256"]), ec_kid: "ec1")

      FakeProvider.put_signing(fp, "ES256")

      assert_accepted(login(ctx, fp, config))
    end
  end

  describe "exchange_code/4: iss (criterion 5)" do
    test "an iss that is not the configured issuer is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "iss", fp.issuer <> "-other"))

      assert_refused(login(ctx, fp, config))
    end

    test "an iss with a trailing slash is refused (exact match)", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "iss", fp.issuer <> "/"))

      assert_refused(login(ctx, fp, config))
    end

    test "a missing iss is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.delete(&1, "iss"))

      assert_refused(login(ctx, fp, config))
    end
  end

  describe "exchange_code/4: aud and azp (criterion 5)" do
    test "an aud string that is not client_id is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "aud", "other-client"))

      assert_refused(login(ctx, fp, config))
    end

    test "an aud list without client_id is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "aud", ["other-client", "account"]))

      assert_refused(login(ctx, fp, config))
    end

    test "a missing aud is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.delete(&1, "aud"))

      assert_refused(login(ctx, fp, config))
    end

    test "an aud list with client_id and azp = client_id is accepted", ctx do
      {fp, config} = start_provider(ctx)

      FakeProvider.put_id_token_claims(
        fp,
        &Map.merge(&1, %{"aud" => ["account", fp.client_id], "azp" => fp.client_id})
      )

      assert_accepted(login(ctx, fp, config))
    end

    test "azp present and not equal to client_id is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "azp", "other-client"))

      assert_refused(login(ctx, fp, config))
    end

    test "azp present and not equal to client_id is refused, also with an aud list", ctx do
      {fp, config} = start_provider(ctx)

      FakeProvider.put_id_token_claims(
        fp,
        &Map.merge(&1, %{"aud" => [fp.client_id, "other-client"], "azp" => "other-client"})
      )

      assert_refused(login(ctx, fp, config))
    end
  end

  describe "exchange_code/4: exp and iat with 60 s skew (criterion 5)" do
    test "exp more than 60 s in the past is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "exp", now() - @skew_outside))

      assert_refused(login(ctx, fp, config))
    end

    test "exp inside the 60 s skew is accepted", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "exp", now() - @skew_inside))

      assert_accepted(login(ctx, fp, config))
    end

    test "a missing exp is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.delete(&1, "exp"))

      assert_refused(login(ctx, fp, config))
    end

    test "iat more than 60 s in the future is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "iat", now() + @skew_outside))

      assert_refused(login(ctx, fp, config))
    end

    test "iat inside the 60 s skew is accepted", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "iat", now() + @skew_inside))

      assert_accepted(login(ctx, fp, config))
    end
  end

  describe "exchange_code/4: nonce (criterion 5)" do
    test "a nonce that is not the flow nonce is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.put(&1, "nonce", random()))

      assert_refused(login(ctx, fp, config))
    end

    test "a missing nonce is refused", ctx do
      {fp, config} = start_provider(ctx)
      FakeProvider.put_id_token_claims(fp, &Map.delete(&1, "nonce"))

      assert_refused(login(ctx, fp, config))
    end

    test "the nonce of another flow is refused", ctx do
      {fp, config} = start_provider(ctx)
      flow = new_flow()
      code = authorize(fp, flow, config)

      other = %{new_flow() | pkce_verifier: flow.pkce_verifier}
      assert_refused(Oidc.exchange_code(ctx.name, code, other, config))
    end
  end

  # -- criterion 6: group claim values ----------------------------------------

  describe "groups/2 (criterion 6)" do
    test "a list of strings gives the groups, unchanged" do
      claims = %{"groups" => ["/mqtt-lens/dev", "Mqtt-Lens-Ops"]}
      assert Oidc.groups(claims, "groups") == ["/mqtt-lens/dev", "Mqtt-Lens-Ops"]
    end

    test "one string gives a list with one group" do
      assert Oidc.groups(%{"groups" => "/mqtt-lens/dev"}, "groups") == ["/mqtt-lens/dev"]
    end

    test "an empty list gives no groups" do
      assert Oidc.groups(%{"groups" => []}, "groups") == []
    end

    test "a number gives no groups" do
      assert Oidc.groups(%{"groups" => 42}, "groups") == []
      assert Oidc.groups(%{"groups" => 1.5}, "groups") == []
    end

    test "a map gives no groups" do
      assert Oidc.groups(%{"groups" => %{"a" => "/mqtt-lens/dev"}}, "groups") == []
    end

    test "a list with a non-string item gives no groups (not a part of the list)" do
      assert Oidc.groups(%{"groups" => ["/mqtt-lens/dev", 1]}, "groups") == []
      assert Oidc.groups(%{"groups" => ["/mqtt-lens/dev", nil]}, "groups") == []
      assert Oidc.groups(%{"groups" => ["/mqtt-lens/dev", ["x"]]}, "groups") == []
      assert Oidc.groups(%{"groups" => ["/mqtt-lens/dev", %{}]}, "groups") == []
    end

    test "a boolean or null gives no groups" do
      assert Oidc.groups(%{"groups" => true}, "groups") == []
      assert Oidc.groups(%{"groups" => nil}, "groups") == []
    end

    test "a missing claim gives no groups" do
      assert Oidc.groups(%{"sub" => "user-1"}, "groups") == []
    end

    test "the claim name is the configured groups_claim (also a namespaced name)" do
      claims = %{
        "groups" => ["/wrong"],
        "https://example.org/groups" => ["/mqtt-lens/dev"]
      }

      assert Oidc.groups(claims, "https://example.org/groups") == ["/mqtt-lens/dev"]
      assert Oidc.groups(claims, "roles") == []
    end
  end
end
