defmodule MqttLens.Auth.OidcJwksDocumentTest do
  @moduledoc """
  The content of the JWKS document: `jwks_uri` answers with status 200 and valid
  JSON that is not a usable key set (ml-0yr).

  Specs: features/oidc-login.md ("Discovery at startup", "Login flow" step 2),
  architecture/observability.md (never-logged values).

  The contract that these tests use:

    * A key set is a JSON object with a `keys` member that is a list with at least
      one key (RFC 7517, section 5). A bare JWK and a bare array of keys are not
      key sets.
    * A document that is not a key set never replaces the cached keys. At a refresh
      the login fails with 400. The worker does not restart, and the cached keys
      work for the next login.
    * At the first load, such a document is a failed load: the worker does not
      become ready and tries again with backoff. It does not stop, because wrong
      JWKS content is not wrong discovery content (decision D3).
    * An empty key set `{"keys": []}` has the same behavior as a document that is
      not a key set.

  Not async: the tests change app env keys, replace `Auth.Sessions`, start the
  worker under its default name, set the Logger level to `:info` (the prod
  level) and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir
  @moduletag :capture_log

  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @flow_cookie "__Host-mlens-flow"

  # The text of each kid is easy to find in a log.
  @known_kid "known-kid-do-not-log-83ac"
  @new_kid "new-kid-do-not-log-4b1d"

  # The refresh limit is 60 s. The tests move the clock of the worker.
  @after_refresh_limit_ms 61_000

  # The limit of each wait. A wait ends at once when its condition is true.
  @wait_ms 9_000
  @warm_up_ms 60_000

  # Valid JSON that is not a key set. `document/2` makes the JSON value.
  @not_key_sets [
    # Not an object.
    :empty_array,
    :array_with_the_key,
    :array_with_an_object,
    :array_with_a_string,
    :string,
    :string_with_a_key_set,
    :number,
    :null,
    :boolean,
    # An object with no `keys` member.
    :empty_object,
    :object_with_other_members,
    :bare_key,
    # `keys` is not a list.
    :keys_is_a_string,
    :keys_is_null,
    :keys_is_an_object,
    :keys_is_a_number,
    # `keys` is a list, but no item is a key.
    :keys_has_a_number,
    :keys_has_an_empty_object,
    :keys_has_an_array
  ]

  # `key` is the public JWK that the provider signs with.
  defp document(:empty_array, _key), do: []
  defp document(:array_with_the_key, key), do: [key]
  defp document(:array_with_an_object, key), do: [%{"kid" => key["kid"]}]
  defp document(:array_with_a_string, key), do: [key["kid"]]
  defp document(:string, key), do: key["kid"]
  defp document(:string_with_a_key_set, key), do: Jason.encode!(%{"keys" => [key]})
  defp document(:number, _key), do: 7
  defp document(:null, _key), do: nil
  defp document(:boolean, _key), do: true
  defp document(:empty_object, _key), do: %{}
  defp document(:object_with_other_members, key), do: %{"kid" => key["kid"], "error" => "x"}
  defp document(:bare_key, key), do: key
  defp document(:keys_is_a_string, key), do: %{"keys" => key["kid"]}
  defp document(:keys_is_null, _key), do: %{"keys" => nil}
  defp document(:keys_is_an_object, key), do: %{"keys" => key}
  defp document(:keys_is_a_number, _key), do: %{"keys" => 1}
  defp document(:keys_has_a_number, _key), do: %{"keys" => [1]}
  defp document(:keys_has_an_empty_object, _key), do: %{"keys" => [%{}]}
  defp document(:keys_has_an_array, _key), do: %{"keys" => [[]]}
  # Key sets.
  defp document(:empty_key_set, _key), do: %{"keys" => []}
  defp document(:more_members, key), do: %{"keys" => [key], "next_update" => 1}
  defp document(:unknown_key_type_last, key), do: %{"keys" => [key, unknown_key()]}
  defp document(:unknown_key_type_first, key), do: %{"keys" => [unknown_key(), key]}

  defp unknown_key, do: %{"kty" => "NEW", "kid" => "other-kid-do-not-log-19fe", "x" => "AQAB"}

  # -- setup ------------------------------------------------------------------

  # The first discovery loads many modules, and that is slow under load
  # (ml-k5y). See `MqttLens.Auth.OidcTest`.
  setup_all do
    fp = FakeProvider.start!()
    start_supervised!({Oidc, name: __MODULE__, issuer: fp.issuer, insecure_http_issuer: true})
    wait_ready(__MODULE__, @warm_up_ms)
  end

  setup ctx do
    keep_env([:oidc, :roles])

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)
    attach_log_probe()

    fp = FakeProvider.start!(kids: [@known_kid])
    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    Application.put_env(:mqtt_lens, :roles, roles())
    start_test_sessions()

    # The worker counts the 60 s of the refresh limit with this clock.
    %{fp: fp, clock: :atomics.new(1, signed: true)}
  end

  defp keep_env(keys) do
    old = for key <- keys, do: {key, Application.fetch_env(:mqtt_lens, key)}
    on_exit(fn -> Enum.each(old, &restore_env/1) end)
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:mqtt_lens, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:mqtt_lens, key)

  defp oidc_config(ctx, fp) do
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, fp.client_secret <> "\n")

    table = %{
      "issuer" => fp.issuer,
      "insecure_http_issuer" => true,
      "client_id" => fp.client_id,
      "client_secret_file" => secret_file,
      "scopes" => ["openid", "groups"]
    }

    OidcConfig.load!(%{"oidc" => table}, @endpoint_url)
  end

  defp roles do
    {:ok, viewer} =
      Role.new(%{
        "name" => "viewer",
        "groups" => ["/mqtt-lens/dev"],
        "allow" => ["plant/#"],
        "deny" => []
      })

    [viewer]
  end

  # :temporary - a worker that crashes does not come back, so a test sees it.
  defp start_worker(ctx) do
    opts = [
      issuer: ctx.fp.issuer,
      insecure_http_issuer: true,
      backoff: {10, 50},
      clock: fn -> :atomics.get(ctx.clock, 1) end
    ]

    start_supervised!(Supervisor.child_spec({Oidc, opts}, restart: :temporary))
  end

  # The worker has the known key. The provider now signs with the new key, and a
  # refresh is permitted.
  defp start_ready_worker(ctx) do
    worker = start_worker(ctx)
    wait_ready(Oidc, @wait_ms)
    FakeProvider.put_kids(ctx.fp, [@new_kid])
    permit_refresh(ctx)
    worker
  end

  defp permit_refresh(ctx), do: :atomics.add(ctx.clock, 1, @after_refresh_limit_ms)

  # The worker can show ready? before it notes the load time. The
  # :sys.get_state/1 call returns after that (see `MqttLens.Auth.OidcTest`).
  defp wait_ready(name, timeout) do
    wait_until(fn -> Oidc.ready?(name) end, timeout)
    _ = :sys.get_state(name)
    :ok
  end

  defp wait_until(fun, timeout \\ @wait_ms),
    do: do_wait_until(fun, System.monotonic_time(:millisecond) + timeout)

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

  # -- provider helpers -------------------------------------------------------

  defp serve(fp, name) do
    FakeProvider.put_jwks_answer(fp, fn body ->
      %{"keys" => [key | _]} = Jason.decode!(body)
      Jason.encode!(document(name, key))
    end)
  end

  defp serve_key_set(fp), do: FakeProvider.put_jwks_answer(fp, & &1)

  defp jwks_hits(fp), do: FakeProvider.hits(fp, :jwks)

  # -- login helpers ----------------------------------------------------------

  # A full login: GET /auth/login, the login at the provider, GET /auth/callback.
  # Gives the conn of the answer, or {:crash, name} when the callback process
  # raises or exits (the user then gets a 500 page).
  defp log_in(fp) do
    conn = get(build_conn(), "/auth/login")
    assert [location] = get_resp_header(conn, "location")
    params = URI.decode_query(URI.parse(location).query)
    code = FakeProvider.authorize(fp, params)
    cookie = conn.resp_cookies[@flow_cookie].value

    {callback(cookie, %{"code" => code, "state" => params["state"]}), code}
  end

  defp callback(cookie, params) do
    build_conn()
    |> put_req_cookie(@flow_cookie, cookie)
    |> get("/auth/callback", params)
  rescue
    error -> {:crash, error.__struct__}
  catch
    :exit, _reason -> {:crash, :exit}
  end

  defp answer({:crash, name}),
    do: flunk("the callback process crashes (500 page): #{inspect(name)}")

  defp answer(%Plug.Conn{} = conn), do: conn

  defp session_count,
    do: Sessions |> :sys.get_state() |> Map.fetch!(:sessions) |> :ets.info(:size)

  defp session_token(conn), do: get_session(conn, token_key("probe-token-for-the-key-name"))

  defp assert_logged_in(result) do
    conn = answer(result)
    assert conn.status in [302, 303], "expected a login, got #{conn.status}"
    assert get_resp_header(conn, "location") == ["/"]
    assert token = session_token(conn), "no session token in the response"
    assert {:ok, %{sub: "user-1"}} = Sessions.lookup(token)
  end

  # The answer of a failed login: 400, one login_failed event, no session.
  defp assert_login_failed(result, events) do
    conn = answer(result)
    assert conn.status == 400
    assert [event] = Enum.filter(events, &event?(&1, :login_failed))
    assert [_, _reason] = Regex.run(~r/\breason=:?([a-z][a-z0-9_]*)\s*\z/, event_text(event))
    refute Enum.any?(events, &event?(&1, :login_success))
    assert session_count() == 0, "a session was made in Auth.Sessions"
    assert session_token(conn) == nil, "the response has a session token"
  end

  defp assert_same_worker(worker) do
    assert Process.alive?(worker), "the worker stopped"
    assert Process.whereis(Oidc) == worker
  end

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_oidc_jwks_document_test_log_probe
    :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  defp probe_events(acc \\ []) do
    receive do
      {:log_probe, event} -> probe_events([event | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp event_text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)
  defp event_text(%{msg: {:report, report}}), do: dump(report)
  defp event_text(%{msg: {format, args}}), do: dump({format, args})

  defp event?(event, name),
    do: Map.get(event.meta, :event) == name or event_text(event) =~ Atom.to_string(name)

  defp dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  # Criterion 5. Each log event of the node counts, also the report of a process
  # that crashes.
  defp assert_no_secret_in_log(events, fp, codes) do
    secrets =
      [{"kid", "kid-do-not-log"}] ++
        Enum.map(codes, &{"code", &1}) ++
        for(tokens <- FakeProvider.issued_tokens(fp), {name, value} <- tokens, do: {name, value})

    for event <- events, {name, value} <- secrets do
      text = event_text(event) <> dump(event.msg) <> dump(event.meta)

      refute String.contains?(text, value),
             "the #{name} is in a log event of level #{event.level}"
    end
  end

  # -- criteria 1, 2 and 5 ----------------------------------------------------

  # The refresh gets the document `name`. The login fails, and the cached keys
  # stay in use.
  defp check_refresh(ctx, name) do
    worker = start_ready_worker(ctx)
    {:ok, cached} = Oidc.jwks()
    hits = jwks_hits(ctx.fp)
    _ = probe_events()

    serve(ctx.fp, name)
    {result, code} = log_in(ctx.fp)
    events = probe_events()

    assert_login_failed(result, events)
    assert jwks_hits(ctx.fp) == hits + 1, "the login did not cause one refresh"
    assert_same_worker(worker)
    assert Oidc.jwks() == {:ok, cached}, "the worker replaced its keys"

    # A token of the known key: the cached keys are sufficient.
    FakeProvider.put_kids(ctx.fp, [@known_kid])
    {result, known_code} = log_in(ctx.fp)
    assert_logged_in(result)
    assert jwks_hits(ctx.fp) == hits + 1
    assert_same_worker(worker)

    assert_no_secret_in_log(events ++ probe_events(), ctx.fp, [code, known_code])
  end

  describe "a refresh for an unknown kid gets a document that is not a key set" do
    for name <- @not_key_sets do
      test "#{name}: the login fails with 400 and the cached keys stay", ctx do
        check_refresh(ctx, unquote(name))
      end
    end

    test "the next refresh waits for the refresh limit and can then get a new key", ctx do
      worker = start_ready_worker(ctx)
      hits = jwks_hits(ctx.fp)
      _ = probe_events()

      serve(ctx.fp, :empty_array)
      {result, _code} = log_in(ctx.fp)
      assert_login_failed(result, probe_events())

      # The failed refresh counts: no new request in the same minute.
      serve_key_set(ctx.fp)
      {result, _code} = log_in(ctx.fp)
      assert_login_failed(result, probe_events())
      assert jwks_hits(ctx.fp) == hits + 1

      permit_refresh(ctx)
      {result, _code} = log_in(ctx.fp)
      assert_logged_in(result)
      assert jwks_hits(ctx.fp) == hits + 2
      assert_same_worker(worker)
    end
  end

  # -- criteria 3 and 5 -------------------------------------------------------

  # Each load gets the document `name`. The worker tries again until it gets a
  # key set.
  defp check_first_load(ctx, name) do
    serve(ctx.fp, name)
    worker = start_worker(ctx)

    wait_until(fn ->
      jwks_hits(ctx.fp) >= 3 or Oidc.ready?() or not Process.alive?(worker)
    end)

    assert_same_worker(worker)
    refute Oidc.ready?(), "the worker is ready with a document that is not a key set"
    assert jwks_hits(ctx.fp) >= 3
    assert Oidc.jwks() == {:error, :not_ready}
    assert get(build_conn(), "/auth/login").status == 503

    serve_key_set(ctx.fp)
    wait_ready(Oidc, @wait_ms)
    assert_same_worker(worker)
    {result, code} = log_in(ctx.fp)
    assert_logged_in(result)

    events = probe_events()
    refute Enum.any?(events, &(&1.level in [:error, :critical, :alert, :emergency]))
    assert_no_secret_in_log(events, ctx.fp, [code])
  end

  describe "the first load gets a document that is not a key set" do
    for name <- @not_key_sets do
      test "#{name}: the worker is not ready and tries again", ctx do
        check_first_load(ctx, unquote(name))
      end
    end
  end

  # -- criterion 4 ------------------------------------------------------------

  describe "an empty key set" do
    test "at a refresh: the login fails with 400 and the cached keys stay", ctx do
      check_refresh(ctx, :empty_key_set)
    end

    test "at the first load: the worker is not ready and tries again", ctx do
      check_first_load(ctx, :empty_key_set)
    end
  end

  describe "a correct key set" do
    test "with one key: a refresh gives a login with the new key", ctx do
      worker = start_ready_worker(ctx)
      hits = jwks_hits(ctx.fp)

      {result, code} = log_in(ctx.fp)
      assert_logged_in(result)
      assert jwks_hits(ctx.fp) == hits + 1
      assert_same_worker(worker)
      assert_no_secret_in_log(probe_events(), ctx.fp, [code])
    end

    test "with two keys: a token of each key gives a login", ctx do
      start_ready_worker(ctx)
      hits = jwks_hits(ctx.fp)

      # The provider signs with the first kid of the list.
      for kids <- [[@new_kid, @known_kid], [@known_kid, @new_kid]] do
        FakeProvider.put_kids(ctx.fp, kids)
        {result, _code} = log_in(ctx.fp)
        assert_logged_in(result)
      end

      assert jwks_hits(ctx.fp) == hits + 1
    end

    test "with more members gives a login with the new key", ctx do
      start_ready_worker(ctx)
      serve(ctx.fp, :more_members)
      {result, _code} = log_in(ctx.fp)
      assert_logged_in(result)
    end

    # RFC 7517, section 5: a client ignores a key with a `kty` that it does not
    # know. Such a key must not make the full key set unusable.
    test "with a key of an unknown type after the new key gives a login", ctx do
      start_ready_worker(ctx)
      serve(ctx.fp, :unknown_key_type_last)
      {result, _code} = log_in(ctx.fp)
      assert_logged_in(result)
    end

    # The acceptance criteria do not say if this login works. But there is no
    # crash, and the worker stays usable.
    test "with a key of an unknown type before the new key does not give a 500 page", ctx do
      worker = start_ready_worker(ctx)
      _ = probe_events()
      serve(ctx.fp, :unknown_key_type_first)
      {result, code} = log_in(ctx.fp)
      events = probe_events()

      if answer(result).status == 400,
        do: assert_login_failed(result, events),
        else: assert_logged_in(result)

      assert_same_worker(worker)
      assert_no_secret_in_log(events, ctx.fp, [code])
    end
  end
end

defmodule MqttLens.Auth.OidcJwksDocumentTest.LogProbe do
  @moduledoc false
  # A :logger handler for the tests. It sends each log event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
end
