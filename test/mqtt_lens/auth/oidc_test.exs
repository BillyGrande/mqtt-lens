defmodule MqttLens.Auth.OidcTest do
  @moduledoc """
  The oidcc provider worker `MqttLens.Auth.Oidc` (ml-afc.4).

  Specs: features/oidc-login.md ("Provider requirements", "Discovery at
  startup", "Token endpoint authentication", "Test and development exception:
  http issuer"), features/web-security.md (form-action),
  architecture/supervision-tree.md, architecture/overview.md (Stack, OIDC).

  The API that these tests use:

    * `start_link/1` (and `child_spec/1`) with the options `:name` (default
      `MqttLens.Auth.Oidc`), `:issuer`, `:insecure_http_issuer`,
      `:backoff` (`{min_ms, max_ms}` of the retry when discovery cannot be
      read) and `:clock` (a 0-arity function that gives monotonic
      milliseconds; it controls the JWKS refresh limit).
    * Wrong discovery content stops the worker with the reason
      `{:bad_discovery, reason}` (also inside `{:shutdown, _}`).
    * `ready?/1`, `provider_configuration/1`, `jwks/1`,
      `token_endpoint_auth_method/1`, `refresh_jwks_for_unknown_kid/2`.
      Each gives `{:error, :not_ready}` (or `false`) when no worker runs or
      discovery did not pass the checks.
    * `check_discovery/2` (pure, no network): a discovery document (string
      keys, as decoded from JSON) and `%{issuer:, insecure_http_issuer:}`.
      It gives `{:ok, %{token_endpoint_auth_method:, form_action_origins:}}`
      or `{:error, reason}`.
    * `request_opts/1` (pure): the oidcc request options for
      `%{issuer:, insecure_http_issuer:}`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc

  @endpoint_keys ~w(authorization_endpoint token_endpoint userinfo_endpoint jwks_uri end_session_endpoint)

  @https_issuer "https://idp.example.org/realms/test"
  @http_issuer "http://127.0.0.1:8080/realms/test"

  @fast_backoff {10, 50}

  # The limit of each wait. A wait ends at once when its condition is true. The
  # limit is less than the request timeout of the app (10 s), so a test still
  # fails when a provider request hangs.
  @wait_ms 9_000
  @warm_up_ms 60_000

  # -- helpers --------------------------------------------------------------

  # ExUnit runs the async modules while Mix compiles the other test files. The
  # first discovery then waits for the code server for each module that it
  # loads (oidcc, httpc, Bandit), and that took more than 4 s under load
  # (ml-k5y). One discovery here loads them, before the limits of the tests.
  setup_all do
    fp = FakeProvider.start!()
    start_supervised!({Oidc, name: __MODULE__, issuer: fp.issuer, insecure_http_issuer: true})
    wait_until(fn -> Oidc.ready?(__MODULE__) end, @warm_up_ms)
  end

  # The worker name is the test name (an atom that exists, unique in this
  # module). No test starts two workers.
  setup %{test: test} do
    Process.put(:oidc_worker_name, test)
    :ok
  end

  defp unique_name, do: Process.get(:oidc_worker_name)

  defp worker_opts(fp, extra \\ []) do
    Keyword.merge(
      [
        name: unique_name(),
        issuer: fp.issuer,
        insecure_http_issuer: true,
        backoff: @fast_backoff
      ],
      extra
    )
  end

  defp start_worker(opts) do
    start_supervised!({Oidc, opts})
    opts[:name]
  end

  defp wait_until(fun, timeout \\ @wait_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met in time")

      true ->
        Process.sleep(10)
        do_wait_until(fun, deadline)
    end
  end

  # The worker can show ready? before it ends the callback that loaded
  # discovery (for example before it notes the JWKS load time). The
  # :sys.get_state/1 call returns only after that callback ended, so a test
  # does not change the clock or the provider during the load.
  defp wait_ready(name) do
    wait_until(fn -> Oidc.ready?(name) end)
    _ = :sys.get_state(name)
    :ok
  end

  # Starts the worker unsupervised and gives the reason why it stopped.
  defp expect_stop(opts) do
    Process.flag(:trap_exit, true)

    case Oidc.start_link(opts) do
      {:error, reason} ->
        unwrap(reason)

      {:ok, pid} ->
        assert_receive {:EXIT, ^pid, reason}, @wait_ms
        unwrap(reason)
    end
  end

  defp unwrap({:shutdown, reason}), do: unwrap(reason)
  defp unwrap(reason), do: reason

  defp https_doc(issuer \\ @https_issuer) do
    %{
      "issuer" => issuer,
      "authorization_endpoint" => issuer <> "/auth",
      "token_endpoint" => issuer <> "/token",
      "userinfo_endpoint" => issuer <> "/userinfo",
      "jwks_uri" => issuer <> "/certs",
      "end_session_endpoint" => issuer <> "/logout",
      "response_types_supported" => ["code"],
      "subject_types_supported" => ["public"],
      "id_token_signing_alg_values_supported" => ["RS256"],
      "token_endpoint_auth_methods_supported" => ["client_secret_basic"]
    }
  end

  defp http_doc, do: https_doc(@http_issuer)

  defp cfg(issuer, insecure?), do: %{issuer: issuer, insecure_http_issuer: insecure?}

  defp kids(jwks) do
    case JOSE.JWK.to_map(jwks) do
      {_, %{"keys" => keys}} -> Enum.map(keys, & &1["kid"])
      {_, %{"kid" => kid}} -> [kid]
    end
  end

  # -- criterion 1: dependency ---------------------------------------------

  describe "dependency (criterion 1, D4)" do
    test "oidcc is loaded and pinned in mix.lock" do
      assert Application.spec(:oidcc, :vsn), "oidcc is not loaded"

      lock = File.read!(Path.expand("../../../mix.lock", __DIR__))
      assert lock =~ ~r/"oidcc": \{:hex, :oidcc, "\d+\.\d+\.\d+"/
    end

    test "oidcc_plug is not a dependency (D4)" do
      mix_exs = File.read!(Path.expand("../../../mix.exs", __DIR__))
      refute mix_exs =~ "oidcc_plug"
      refute Application.spec(:oidcc_plug, :vsn)
    end
  end

  # -- criterion 2: issuer -------------------------------------------------

  describe "discovery issuer (criterion 2)" do
    test "an equal issuer is accepted" do
      assert {:ok, %{}} = Oidc.check_discovery(https_doc(), cfg(@https_issuer, false))
    end

    test "a different issuer is refused" do
      doc = %{https_doc() | "issuer" => "https://other.example.org/realms/test"}

      assert {:error, {:issuer_mismatch, _}} =
               Oidc.check_discovery(doc, cfg(@https_issuer, false))
    end

    test "the match is an exact string match (trailing slash, case)" do
      for other <- [@https_issuer <> "/", String.upcase(@https_issuer)] do
        doc = %{https_doc() | "issuer" => other}

        assert {:error, {:issuer_mismatch, _}} =
                 Oidc.check_discovery(doc, cfg(@https_issuer, false)),
               "issuer #{other} must be refused"
      end
    end

    test "a missing issuer is refused" do
      doc = Map.delete(https_doc(), "issuer")

      assert {:error, {:issuer_mismatch, _}} =
               Oidc.check_discovery(doc, cfg(@https_issuer, false))
    end

    test "the fake provider with an issuer mismatch stops the worker (fail closed)" do
      fp = FakeProvider.start!()
      FakeProvider.put_discovery(fp, &%{&1 | "issuer" => fp.issuer <> "-other"})

      capture_log(fn ->
        assert {:bad_discovery, {:issuer_mismatch, _}} = expect_stop(worker_opts(fp))
      end)
    end
  end

  # -- criterion 3: https endpoints ----------------------------------------

  describe "endpoint URLs (criterion 3)" do
    test "https endpoints with an https issuer are accepted (key false)" do
      assert {:ok, _} = Oidc.check_discovery(https_doc(), cfg(@https_issuer, false))
    end

    test "https endpoints with an https issuer are accepted (key true)" do
      assert {:ok, _} = Oidc.check_discovery(https_doc(), cfg(@https_issuer, true))
    end

    for key <- @endpoint_keys do
      @key key

      test "an http #{key} with an https issuer is refused when the key is false" do
        doc = Map.put(https_doc(), @key, "http://idp.example.org/realms/test/x")

        assert {:error, {:insecure_endpoint, @key}} =
                 Oidc.check_discovery(doc, cfg(@https_issuer, false))
      end

      test "an http #{key} with an https issuer is refused also when the key is true" do
        doc = Map.put(https_doc(), @key, "http://idp.example.org/realms/test/x")

        assert {:error, {:insecure_endpoint, @key}} =
                 Oidc.check_discovery(doc, cfg(@https_issuer, true))
      end

      test "an http #{key} with an http issuer is accepted when the key is true" do
        doc = Map.put(http_doc(), @key, "http://127.0.0.1:8080/realms/test/x")

        assert {:ok, _} = Oidc.check_discovery(doc, cfg(@http_issuer, true))
      end

      test "a #{key} with another scheme is refused" do
        doc = Map.put(https_doc(), @key, "ftp://idp.example.org/x")

        assert {:error, {:insecure_endpoint, @key}} =
                 Oidc.check_discovery(doc, cfg(@https_issuer, true))
      end
    end

    test "an http issuer with the key false is refused" do
      assert {:error, :insecure_issuer} =
               Oidc.check_discovery(http_doc(), cfg(@http_issuer, false))
    end

    test "an http issuer with the key true and https endpoints is accepted" do
      doc =
        Enum.reduce(@endpoint_keys, http_doc(), fn key, doc ->
          Map.put(doc, key, "https://idp.example.org/#{key}")
        end)

      assert {:ok, _} = Oidc.check_discovery(doc, cfg(@http_issuer, true))
    end

    test "userinfo_endpoint and end_session_endpoint are optional" do
      doc = Map.drop(https_doc(), ["userinfo_endpoint", "end_session_endpoint"])

      assert {:ok, _} = Oidc.check_discovery(doc, cfg(@https_issuer, false))
    end

    for key <- ~w(authorization_endpoint token_endpoint jwks_uri) do
      @key key

      test "a missing #{key} is refused" do
        doc = Map.delete(https_doc(), @key)

        assert {:error, {:missing_endpoint, @key}} =
                 Oidc.check_discovery(doc, cfg(@https_issuer, false))
      end
    end

    test "the worker stops for an http issuer when the key is false" do
      fp = FakeProvider.start!()

      capture_log(fn ->
        assert {:bad_discovery, :insecure_issuer} =
                 expect_stop(worker_opts(fp, insecure_http_issuer: false))
      end)
    end

    test "with the key true, the worker accepts the http provider" do
      fp = FakeProvider.start!()
      name = start_worker(worker_opts(fp))

      wait_ready(name)
      assert {:ok, %{issuer: issuer}} = Oidc.provider_configuration(name)
      assert issuer == fp.issuer
    end
  end

  # -- criterion 4: token endpoint auth method ------------------------------

  describe "token endpoint authentication (criterion 4)" do
    defp with_methods(methods) do
      Map.put(https_doc(), "token_endpoint_auth_methods_supported", methods)
    end

    test "rule 1: the list has client_secret_basic -> client_secret_basic" do
      for methods <- [
            ["client_secret_basic"],
            ["client_secret_post", "client_secret_basic"],
            ["private_key_jwt", "client_secret_basic", "client_secret_post"]
          ] do
        assert {:ok, %{token_endpoint_auth_method: :client_secret_basic}} =
                 Oidc.check_discovery(with_methods(methods), cfg(@https_issuer, false)),
               "methods #{inspect(methods)}"
      end
    end

    test "rule 1: no list in the document -> client_secret_basic" do
      doc = Map.delete(https_doc(), "token_endpoint_auth_methods_supported")

      assert {:ok, %{token_endpoint_auth_method: :client_secret_basic}} =
               Oidc.check_discovery(doc, cfg(@https_issuer, false))
    end

    test "rule 2: client_secret_post but no client_secret_basic -> client_secret_post" do
      for methods <- [["client_secret_post"], ["private_key_jwt", "client_secret_post"]] do
        assert {:ok, %{token_endpoint_auth_method: :client_secret_post}} =
                 Oidc.check_discovery(with_methods(methods), cfg(@https_issuer, false)),
               "methods #{inspect(methods)}"
      end
    end

    test "rule 3: no supported method -> refused with the methods of the provider" do
      methods = ["private_key_jwt", "tls_client_auth"]

      assert {:error, {:unsupported_token_endpoint_auth_methods, ^methods}} =
               Oidc.check_discovery(with_methods(methods), cfg(@https_issuer, false))
    end

    test "rule 3: an empty list is refused" do
      assert {:error, {:unsupported_token_endpoint_auth_methods, []}} =
               Oidc.check_discovery(with_methods([]), cfg(@https_issuer, false))
    end

    test "rule 3: the worker stops and the log names the supported methods" do
      fp = FakeProvider.start!()

      FakeProvider.put_discovery(
        fp,
        &Map.put(&1, "token_endpoint_auth_methods_supported", [
          "private_key_jwt",
          "tls_client_auth"
        ])
      )

      log =
        capture_log(fn ->
          assert {:bad_discovery, {:unsupported_token_endpoint_auth_methods, _}} =
                   expect_stop(worker_opts(fp))
        end)

      assert log =~ "private_key_jwt"
      assert log =~ "tls_client_auth"
    end

    test "the worker gives the selected method" do
      fp = FakeProvider.start!()

      FakeProvider.put_discovery(
        fp,
        &Map.put(&1, "token_endpoint_auth_methods_supported", ["client_secret_post"])
      )

      name = start_worker(worker_opts(fp))
      wait_ready(name)

      assert Oidc.token_endpoint_auth_method(name) == {:ok, :client_secret_post}
    end
  end

  # -- criterion 5: TLS request options -------------------------------------

  describe "request options (criterion 5)" do
    defp assert_tls_checks(opts) do
      assert is_map(opts)
      ssl = Map.fetch!(opts, :ssl)

      assert ssl[:verify] == :verify_peer

      cacerts = ssl[:cacerts]
      cacertfile = ssl[:cacertfile]

      assert (is_list(cacerts) and cacerts != []) or
               (is_binary(cacertfile) or is_list(cacertfile)),
             "no CA store in #{inspect(ssl)}"

      refute ssl[:server_name_indication] == :disable

      match_fun = get_in(ssl, [:customize_hostname_check, :match_fun])
      assert is_function(match_fun), "no host name check for wildcard certificates"
    end

    test "an https issuer gets verify_peer, a CA store and a host name check" do
      assert_tls_checks(Oidc.request_opts(cfg(@https_issuer, false)))
    end

    test "an https issuer with the key true gets the same TLS checks" do
      assert_tls_checks(Oidc.request_opts(cfg(@https_issuer, true)))
    end

    test "verify_none is never given" do
      for config <- [cfg(@https_issuer, false), cfg(@https_issuer, true), cfg(@http_issuer, true)] do
        ssl = config |> Oidc.request_opts() |> Map.get(:ssl, [])
        refute ssl[:verify] == :verify_none
      end
    end
  end

  # -- criterion 6: JWKS ----------------------------------------------------

  describe "JWKS (criterion 6)" do
    setup do
      {:ok, clock} = start_supervised({Agent, fn -> 0 end})
      %{clock: clock, now: fn -> Agent.get(clock, & &1) end}
    end

    defp set_clock(clock, ms), do: Agent.update(clock, fn _ -> ms end)

    test "the JWKS comes from jwks_uri and is cached by the worker", %{now: now} do
      fp = FakeProvider.start!(kids: ["k1"])
      name = start_worker(worker_opts(fp, clock: now))
      wait_ready(name)

      for _ <- 1..5 do
        assert {:ok, jwks} = Oidc.jwks(name)
        assert kids(jwks) == ["k1"]
      end

      assert FakeProvider.hits(fp, :jwks) == 1
    end

    test "an unknown kid refreshes the JWKS at most one time per minute",
         %{clock: clock, now: now} do
      fp = FakeProvider.start!(kids: ["k1"])
      name = start_worker(worker_opts(fp, clock: now))
      wait_ready(name)
      assert FakeProvider.hits(fp, :jwks) == 1

      FakeProvider.put_kids(fp, ["k1", "k2"])

      set_clock(clock, 61_000)
      assert {:ok, jwks} = Oidc.refresh_jwks_for_unknown_kid(name, "k2")
      assert "k2" in kids(jwks)
      assert FakeProvider.hits(fp, :jwks) == 2

      assert {:ok, jwks} = Oidc.jwks(name)
      assert "k2" in kids(jwks)

      # Within the same minute: no new request.
      FakeProvider.put_kids(fp, ["k3"])
      _ = Oidc.refresh_jwks_for_unknown_kid(name, "k3")
      set_clock(clock, 61_000 + 59_000)
      _ = Oidc.refresh_jwks_for_unknown_kid(name, "k3")
      assert FakeProvider.hits(fp, :jwks) == 2

      # One minute after the last refresh: a new request.
      set_clock(clock, 61_000 + 60_000)
      assert {:ok, jwks} = Oidc.refresh_jwks_for_unknown_kid(name, "k3")
      assert "k3" in kids(jwks)
      assert FakeProvider.hits(fp, :jwks) == 3
    end
  end

  # -- criterion 7: form-action origins -------------------------------------

  describe "form-action origins (criterion 7)" do
    defp origins(doc, config) do
      assert {:ok, %{form_action_origins: origins}} = Oidc.check_discovery(doc, config)
      assert origins == Enum.uniq(origins), "duplicate origins: #{inspect(origins)}"
      Enum.sort(origins)
    end

    test "same origin for all: only the issuer origin" do
      assert origins(https_doc(), cfg(@https_issuer, false)) == ["https://idp.example.org"]
    end

    test "authorization_endpoint and end_session_endpoint on other origins are added" do
      doc =
        https_doc()
        |> Map.put("authorization_endpoint", "https://login.example.org:8443/authorize")
        |> Map.put("end_session_endpoint", "https://logout.example.net/end")

      assert origins(doc, cfg(@https_issuer, false)) ==
               Enum.sort([
                 "https://idp.example.org",
                 "https://login.example.org:8443",
                 "https://logout.example.net"
               ])
    end

    test "token_endpoint, userinfo_endpoint and jwks_uri origins are not added" do
      doc =
        https_doc()
        |> Map.put("token_endpoint", "https://token.example.org/t")
        |> Map.put("userinfo_endpoint", "https://userinfo.example.org/u")
        |> Map.put("jwks_uri", "https://keys.example.org/k")

      assert origins(doc, cfg(@https_issuer, false)) == ["https://idp.example.org"]
    end

    test "the default port is not in the origin" do
      doc =
        https_doc()
        |> Map.put("authorization_endpoint", "https://login.example.org:443/authorize")

      assert origins(doc, cfg(@https_issuer, false)) ==
               Enum.sort(["https://idp.example.org", "https://login.example.org"])
    end

    test "an issuer with a port keeps the port" do
      issuer = "https://kc.example:8443/realms/test"

      assert origins(https_doc(issuer), cfg(issuer, false)) == ["https://kc.example:8443"]
    end

    test "http origins only with the key true and an http issuer" do
      doc =
        http_doc()
        |> Map.put("authorization_endpoint", "http://localhost:9000/auth")
        |> Map.put("end_session_endpoint", "https://logout.example.net/end")

      assert origins(doc, cfg(@http_issuer, true)) ==
               Enum.sort([
                 "http://127.0.0.1:8080",
                 "http://localhost:9000",
                 "https://logout.example.net"
               ])
    end

    test "with an https issuer, no http origin is possible (key false or true)" do
      doc = Map.put(https_doc(), "authorization_endpoint", "http://login.example.org/a")

      for insecure? <- [false, true] do
        assert {:error, {:insecure_endpoint, "authorization_endpoint"}} =
                 Oidc.check_discovery(doc, cfg(@https_issuer, insecure?))
      end
    end
  end

  # -- criterion 8: unreachable discovery (D3) ------------------------------

  describe "discovery that cannot be read (criterion 8, D3)" do
    test "an HTTP error does not stop the worker; the API is not ready" do
      fp = FakeProvider.start!(available: false)

      capture_log(fn ->
        name = start_worker(worker_opts(fp))
        pid = Process.whereis(name)

        wait_until(fn -> FakeProvider.hits(fp, :discovery) >= 3 end)

        assert Process.alive?(pid)
        assert Process.whereis(name) == pid
        refute Oidc.ready?(name)
        assert Oidc.provider_configuration(name) == {:error, :not_ready}
        assert Oidc.jwks(name) == {:error, :not_ready}
        assert Oidc.token_endpoint_auth_method(name) == {:error, :not_ready}
        assert Oidc.refresh_jwks_for_unknown_kid(name, "k1") == {:error, :not_ready}
      end)
    end

    test "a provider that is not reachable does not stop the worker" do
      # A port with no listener: open and close a socket to get a free port.
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)
      issuer = "http://127.0.0.1:#{port}/realms/test"

      capture_log(fn ->
        name =
          start_worker(
            name: unique_name(),
            issuer: issuer,
            insecure_http_issuer: true,
            backoff: @fast_backoff
          )

        pid = Process.whereis(name)
        Process.sleep(200)

        assert Process.alive?(pid)
        refute Oidc.ready?(name)
        assert Oidc.provider_configuration(name) == {:error, :not_ready}
      end)
    end

    test "the worker tries again with backoff and becomes ready" do
      fp = FakeProvider.start!(available: false)

      capture_log(fn ->
        name = start_worker(worker_opts(fp))
        wait_until(fn -> FakeProvider.hits(fp, :discovery) >= 2 end)
        refute Oidc.ready?(name)

        FakeProvider.set_available(fp, true)
        wait_ready(name)

        assert {:ok, %{issuer: issuer}} = Oidc.provider_configuration(name)
        assert issuer == fp.issuer
      end)
    end

    test "wrong content after a retry stops the worker (fail closed)" do
      fp = FakeProvider.start!(available: false)

      capture_log(fn ->
        Process.flag(:trap_exit, true)
        {:ok, pid} = Oidc.start_link(worker_opts(fp))
        wait_until(fn -> FakeProvider.hits(fp, :discovery) >= 2 end)

        FakeProvider.put_discovery(fp, &%{&1 | "issuer" => "http://127.0.0.1:1/other"})
        FakeProvider.set_available(fp, true)

        assert_receive {:EXIT, ^pid, reason}, @wait_ms
        assert {:bad_discovery, {:issuer_mismatch, _}} = unwrap(reason)
      end)
    end

    test "with no worker the API fails closed" do
      name = unique_name()

      refute Oidc.ready?(name)
      assert Oidc.provider_configuration(name) == {:error, :not_ready}
      assert Oidc.jwks(name) == {:error, :not_ready}
      assert Oidc.token_endpoint_auth_method(name) == {:error, :not_ready}
      assert Oidc.refresh_jwks_for_unknown_kid(name, "k1") == {:error, :not_ready}
    end

    test "the application does not start the worker in MIX_ENV=test" do
      assert Process.whereis(MqttLens.Auth.Oidc) == nil
    end
  end
end
