defmodule MqttLensWeb.AuthRateLimitIpv6Test do
  @moduledoc """
  The rate limit of `/auth/*` for IPv6 clients: one /64 network is one client
  (ml-bf6).

  Specs: features/web-security.md ("Request limits", "Client IP selection"),
  architecture/threat-model.md (T2). `MqttLensWeb.AuthRateLimitTest` has the
  contract of the limit. It does not change.

  Reason: one IPv6 client normally has a full /64 (2^64 addresses). With one
  bucket for each address, it uses a new address for each request, and the
  limit does not stop it.

  Contract for the implementer:

    * An IPv6 client IP uses the bucket of its first 64 address bits. An IPv4
      client IP uses the bucket of its full address. An IPv4-mapped address is
      an IPv4 address.
    * Only the bucket changes. `MqttLensWeb.ClientIp.client_ip/2` and the log
      line keep the full address, and the rules for `trusted_proxies` use the
      full address.
    * The tests do not look at the shape of the bucket key.

  All addresses are from the documentation ranges. The setup fills all buckets,
  so a test can use fixed addresses.

  Not async: the tests change app env keys, stop `MqttLens.RateLimit`, set the
  Logger level and add a `:logger` handler.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Flows
  alias MqttLens.Auth.Oidc
  alias MqttLens.Config.Oidc, as: OidcConfig
  alias MqttLens.RateLimit
  alias MqttLensWeb.ClientIp

  @moduletag :tmp_dir
  @moduletag :capture_log

  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]

  # The reverse proxy of the X-Forwarded-For tests.
  @proxy "2001:db8:ffff:1::5"

  setup ctx do
    keep_env([:oidc, :trusted_proxies])
    Application.put_env(:mqtt_lens, :trusted_proxies, [{ip(@proxy), 128}])
    put_oidc(ctx, "https://idp.test", %{})

    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)
    attach_log_probe()

    rewind(:timer.minutes(5))
    :ok
  end

  defp keep_env(keys) do
    old = for key <- keys, do: {key, Application.fetch_env(:mqtt_lens, key)}
    on_exit(fn -> Enum.each(old, &restore_env/1) end)
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:mqtt_lens, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:mqtt_lens, key)

  defp put_oidc(ctx, issuer, extra) do
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, "test-client-secret\n")

    table =
      Map.merge(
        %{"issuer" => issuer, "client_id" => "mqtt-lens", "client_secret_file" => secret_file},
        extra
      )

    Application.put_env(:mqtt_lens, :oidc, OidcConfig.load!(%{"oidc" => table}, @endpoint_url))
  end

  # -- request helpers --------------------------------------------------------

  defp ip(text) do
    {:ok, ip} = text |> String.to_charlist() |> :inet.parse_strict_address()
    ip
  end

  # A request of the client `text`: directly, or through the trusted proxy.
  # The first entry of the header comes from the client and has no effect.
  defp from(:peer, text), do: put_peer(build_conn(), ip(text))

  defp from(:forwarded, text) do
    :peer
    |> from(@proxy)
    |> put_req_header("x-forwarded-for", "198.51.100.250, #{text}")
  end

  defp request(via, text, path), do: dispatch(from(via, text), @endpoint, :get, path, nil)

  defp status(via, text, path \\ "/auth/logged-out"), do: request(via, text, path).status

  # Uses the burst of the client `text`, and makes sure that the bucket is empty.
  defp empty_bucket(via, text) do
    for _ <- 1..5, do: assert(status(via, text) == 200)
    assert status(via, text) == 429
    :ok
  end

  # Makes `ms` of time pass for all buckets.
  defp rewind(ms) do
    for {key, tokens, time} <- :ets.tab2list(RateLimit) do
      :ets.insert(RateLimit, {key, tokens, time - ms})
    end
  end

  # -- log helpers ------------------------------------------------------------

  defp attach_log_probe do
    id = :mqtt_lens_auth_rate_limit_ipv6_test_log_probe
    _ = :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  # The texts of the rate_limited events since the last call.
  defp limited_texts(acc \\ []) do
    receive do
      {:log_probe, %{meta: %{event: :rate_limited}, msg: {:string, chardata}}} ->
        limited_texts([IO.chardata_to_string(chardata) | acc])

      {:log_probe, _other} ->
        limited_texts(acc)
    after
      100 -> Enum.reverse(acc)
    end
  end

  # -- criterion 1 ------------------------------------------------------------

  for via <- [:peer, :forwarded] do
    describe "one /64 network is one client, #{via} (criterion 1)" do
      @describetag via: via

      test "a new address for each request does not avoid the limit", %{via: via} do
        for n <- 1..5, do: assert(status(via, "2001:db8:1:1::#{n}") == 200)
        for n <- 6..12, do: assert(status(via, "2001:db8:1:1::#{n}") == 429)
      end

      # Each address differs from 2001:db8:1:2:: in other bits of the last 64.
      for other <- [
            "2001:db8:1:2::1",
            "2001:db8:1:2:0:0:1:0",
            "2001:db8:1:2:0:1::",
            "2001:db8:1:2:1::",
            "2001:db8:1:2:8000::",
            "2001:db8:1:2:ffff:ffff:ffff:ffff"
          ] do
        @other other

        test "#{other} uses the bucket of 2001:db8:1:2::", %{via: via} do
          empty_bucket(via, "2001:db8:1:2::")
          assert status(via, @other) == 429
        end
      end

      test "a network with zero groups: the short text hides the network", %{via: via} do
        # All are in 2001:db8:0:0::/64. The text after "2001:db8::" is host bits.
        empty_bucket(via, "2001:db8::1")

        for other <- ["2001:db8::2", "2001:db8::1:0:0:1", "2001:db8::a:b:c:d"] do
          assert status(via, other) == 429, "#{other} is not limited"
        end
      end

      test "the addresses of one network share the bucket for all routes", %{via: via} do
        assert status(via, "2001:db8:1:3::a", "/auth/login") == 503
        assert status(via, "2001:db8:1:3::b", "/auth/callback") == 400
        for n <- 1..3, do: assert(status(via, "2001:db8:1:3::c#{n}") == 200)

        for path <- ["/auth/login", "/auth/callback", "/auth/logged-out"] do
          assert status(via, "2001:db8:1:3::d", path) == 429
        end
      end
    end
  end

  describe "one /64 network is one client (criterion 1)" do
    test "a direct client and a client behind the proxy share the bucket" do
      empty_bucket(:peer, "2001:db8:1:4::1")
      assert status(:forwarded, "2001:db8:1:4::2") == 429
    end

    test "one network cannot fill Auth.Flows (T2)", ctx do
      fp = FakeProvider.start!()
      put_oidc(ctx, fp.issuer, %{"insecure_http_issuer" => true})
      start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
      wait_ready()
      before = flow_count()

      statuses = for n <- 1..10, do: status(:peer, "2001:db8:1:5::#{n}", "/auth/login")

      assert statuses == List.duplicate(302, 5) ++ List.duplicate(429, 5)
      assert flow_count() - before == 5
    end

    defp flow_count, do: Flows |> :sys.get_state() |> Map.fetch!(:flows) |> :ets.info(:size)

    defp wait_ready(tries \\ 500) do
      cond do
        Oidc.ready?() ->
          :ok

        tries == 0 ->
          flunk("the provider worker did not become ready")

        true ->
          Process.sleep(10)
          wait_ready(tries - 1)
      end
    end
  end

  # -- criterion 2 ------------------------------------------------------------

  for via <- [:peer, :forwarded] do
    describe "different /64 networks, #{via} (criterion 2)" do
      @describetag via: via

      # The host bits are the same. The networks differ in one bit each: the
      # last bit of the /64, the first bit of group 4, the last and the first
      # bit of group 3.
      for other <- [
            "2001:db8:2:3::1",
            "2001:db8:2:8002::1",
            "2001:db8:3:2::1",
            "2001:db8:8002:2::1"
          ] do
        @other other

        test "#{other} does not use the bucket of 2001:db8:2:2::1", %{via: via} do
          empty_bucket(via, "2001:db8:2:2::1")
          empty_bucket(via, @other)
        end
      end

      test "a similar text is not the same network", %{via: via} do
        # 2001:db8:0:0::/64, but the text starts as 2001:db8:0:1::/64 without
        # the zero groups.
        empty_bucket(via, "2001:db8:0:1::1")
        empty_bucket(via, "2001:db8::1:0:0:1")

        # The text of the first network is the start of the text of the second.
        empty_bucket(via, "2001:db8:2:1::1")
        empty_bucket(via, "2001:db8:2:1a::1")
      end
    end
  end

  describe "the text form (criterion 2)" do
    test "all text forms of the addresses of one network use one bucket" do
      empty_bucket(:forwarded, "2001:db8:0:a::7")

      for form <- [
            "2001:DB8:0:A::7",
            "2001:0db8:0000:000a:0000:0000:0000:0007",
            "2001:db8::a:0:0:0:7",
            "2001:db8:0:a::0.0.0.7",
            "2001:db8::a:ffff:ffff:192.0.2.1"
          ] do
        assert status(:forwarded, form) == 429, "#{form} is not limited"
      end
    end
  end

  # -- criterion 3 ------------------------------------------------------------

  for via <- [:peer, :forwarded] do
    describe "IPv4 clients, #{via} (criterion 3)" do
      @describetag via: via

      test "each address has its own bucket", %{via: via} do
        empty_bucket(via, "192.0.2.10")

        for other <- ["192.0.2.11", "192.0.2.138", "198.51.100.10", "203.0.113.10"] do
          empty_bucket(via, other)
        end
      end

      test "each IPv4-mapped address has its own bucket", %{via: via} do
        # All mapped addresses are in one IPv6 /64 network.
        empty_bucket(via, "::ffff:192.0.2.20")
        empty_bucket(via, "::ffff:192.0.2.21")
      end

      test "an IPv4-mapped address uses the bucket of its IPv4 address", %{via: via} do
        empty_bucket(via, "::ffff:192.0.2.30")
        assert status(via, "192.0.2.30") == 429

        empty_bucket(via, "192.0.2.31")
        assert status(via, "::ffff:192.0.2.31") == 429
      end
    end
  end

  # -- criterion 4 ------------------------------------------------------------

  describe "the full address (criterion 4)" do
    for via <- [:peer, :forwarded] do
      @via via

      test "the log line has the address of the refused request, #{via}" do
        for n <- 1..5, do: assert(status(@via, "2001:db8:4:1::#{n}") == 200)
        assert limited_texts() == []

        for address <- ["2001:db8:4:1::6", "2001:db8:4:1:a:b:c:d"] do
          assert status(@via, address) == 429
          assert [text] = limited_texts()
          assert "ip=#{address}" in String.split(text)
        end
      end

      test "the log line of an IPv4 client has the IPv4 address, #{via}" do
        empty_bucket(@via, "::ffff:192.0.2.40")
        assert [text] = limited_texts()
        assert "ip=192.0.2.40" in String.split(text)
      end
    end

    test "client_ip/2 gives the full address" do
      trusted = [{ip(@proxy), 128}]
      address = "2001:db8:4:2:a:b:c:d"

      for via <- [:peer, :forwarded] do
        assert ClientIp.client_ip(from(via, address), trusted) == ip(address)
      end
    end

    test "a neighbor of the proxy in its /64 network is not a trusted proxy" do
      neighbor = "2001:db8:ffff:1::6"

      forged = fn n ->
        :peer
        |> from(neighbor)
        |> put_req_header("x-forwarded-for", "2001:db8:4:#{n}::1")
        |> dispatch(@endpoint, :get, "/auth/logged-out", nil)
      end

      for n <- 11..15, do: assert(forged.(n).status == 200)
      assert forged.(16).status == 429
      assert [text] = limited_texts()
      assert "ip=#{neighbor}" in String.split(text)
    end

    test "a client in the /64 network of the proxy is the client, not the proxy" do
      client = "2001:db8:ffff:1::7"
      empty_bucket(:forwarded, client)
      assert [text] = limited_texts()
      assert "ip=#{client}" in String.split(text)
    end
  end

  # -- criterion 5 ------------------------------------------------------------

  describe "the numbers and the answers for a /64 network (criterion 5)" do
    test "after the burst, one request passes each 6 s for the full network" do
      for n <- 1..5, do: assert(status(:peer, "2001:db8:5:1::#{n}") == 200)

      for n <- 1..10 do
        rewind(3_000)
        assert status(:peer, "2001:db8:5:1:a::#{n}") == 429
        rewind(3_000)
        assert status(:peer, "2001:db8:5:1:b::#{n}") == 200
        assert status(:peer, "2001:db8:5:1:c::#{n}") == 429
      end
    end

    test "the 429 answer has the generic text, the security headers and no cookie" do
      for n <- 1..5, do: assert(status(:peer, "2001:db8:5:2::#{n}") == 200)
      conn = request(:peer, "2001:db8:5:2::6", "/auth/login")

      assert conn.status == 429
      assert conn.halted
      assert conn.resp_body == "Too many requests."
      assert get_resp_header(conn, "set-cookie") == []
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "default-src 'none'"
    end

    test "/auth/* fails closed for an IPv6 client when the limiter does not run" do
      :ok = Supervisor.terminate_child(MqttLens.Supervisor, RateLimit)
      on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, RateLimit) end)

      status =
        try do
          status(:peer, "2001:db8:5:3::1")
        rescue
          error -> Plug.Exception.status(error)
        end

      assert status >= 500
    end
  end

  defmodule LogProbe do
    @moduledoc false
    # A :logger handler that sends each event to the test process.
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
  end
end
