defmodule MqttLensWeb.ClientIpTest do
  @moduledoc """
  `MqttLensWeb.ClientIp`: the client IP for the rate limit (ml-afc.11, T2).

  Spec: features/web-security.md, "Request limits", "Client IP selection"
  (rules 1 to 6), architecture/deployment.md ("Reverse proxy contract", P4).

  Contract for the implementer (`lib/mqtt_lens_web/client_ip.ex`, OTP only, no
  `remote_ip`):

    * `client_ip(conn, trusted_proxies)` returns an `t::inet.ip_address/0`
      tuple. It is a pure function: it does not read the app env and does not
      change the conn. It never raises for a header value.
    * The TCP peer is `conn.remote_ip`. No plug may change `conn.remote_ip`
      before this call.
    * `trusted_proxies` is the checked list of `MqttLens.Config.load!/2`: a
      list of `{network_address_tuple, prefix_length}`, for example
      `[{{10, 0, 0, 0}, 8}]`.
    * Only the header `x-forwarded-for` is read, and only when the peer is in
      `trusted_proxies`. The values of more than one header are joined in the
      order of the request.
    * An entry is an IP address only when `:inet.parse_strict_address/1`
      accepts it after a trim of spaces and tabs. The short, octal and hex
      IPv4 forms ("10.1", "010.0.0.1"), a port and brackets are not valid.
    * IPv4-mapped IPv6 addresses (`::ffff:a.b.c.d`) are the same as the IPv4
      address, for the peer and for an entry. The result is the IPv4 tuple.
      Reason: in prod the endpoint listens on `::`, so the peer address of an
      IPv4 proxy is `::ffff:10.0.0.5`. Without this rule, the CIDR
      `10.0.0.0/8` does not match, and all clients share the limit of the
      proxy.
    * An IPv4 address is never in an IPv6 CIDR, and the reverse.
  """
  use ExUnit.Case, async: true

  import Plug.Test, only: [conn: 2, put_peer_data: 2]

  alias MqttLensWeb.ClientIp

  @proxy {10, 0, 0, 5}
  # One proxy pod.
  @one [{{10, 0, 0, 5}, 32}]
  # A proxy network.
  @lan [{{10, 0, 0, 0}, 24}]

  # `headers` is a list, because a request can have the same header more than
  # one time.
  defp client_ip(peer, headers, trusted) do
    %{conn(:get, "/auth/login") | remote_ip: peer, req_headers: headers}
    |> put_peer_data(%{address: peer, port: 40_000, ssl_cert: nil})
    |> ClientIp.client_ip(trusted)
  end

  defp xff(values), do: for(value <- List.wrap(values), do: {"x-forwarded-for", value})

  describe "the TCP peer is not in trusted_proxies (rules 1 and 6)" do
    test "127.0.0.1 with [] and a forged X-Forwarded-For gives the peer" do
      assert client_ip({127, 0, 0, 1}, xff("203.0.113.7"), []) == {127, 0, 0, 1}
    end

    for {label, peer} <- [
          {"10.0.0.0/8", {10, 1, 2, 3}},
          {"172.16.0.0/12", {172, 16, 0, 9}},
          {"192.168.0.0/16", {192, 168, 1, 1}},
          {"a public address", {192, 0, 2, 1}},
          {"::1", {0, 0, 0, 0, 0, 0, 0, 1}},
          {"fc00::/7", {0xFD00, 0, 0, 0, 0, 0, 0, 5}}
        ] do
      @peer peer

      test "no range is a proxy by default: #{label}" do
        assert client_ip(@peer, xff("203.0.113.7"), []) == @peer
      end
    end

    test "a peer next to the trusted address gives the peer" do
      assert client_ip({10, 0, 0, 6}, xff("203.0.113.7"), @one) == {10, 0, 0, 6}
    end

    test "a peer outside the CIDR cannot name a trusted proxy in the header" do
      assert client_ip({192, 0, 2, 1}, xff("203.0.113.7, 10.0.0.5"), @lan) == {192, 0, 2, 1}
    end
  end

  describe "the TCP peer is in trusted_proxies (rule 2)" do
    test "the entry that the proxy appended wins over the entry of the client" do
      assert client_ip(@proxy, xff("198.51.100.1, 203.0.113.7"), @one) == {203, 0, 113, 7}
    end

    test "one entry gives this entry" do
      assert client_ip(@proxy, xff("203.0.113.7"), @one) == {203, 0, 113, 7}
    end

    test "trusted entries at the right end are skipped" do
      assert client_ip(@proxy, xff("203.0.113.7, 10.0.0.6"), @lan) == {203, 0, 113, 7}

      assert client_ip(@proxy, xff("198.51.100.1, 203.0.113.7, 10.0.0.7, 10.0.0.6"), @lan) ==
               {203, 0, 113, 7}
    end

    test "a trusted entry to the left of the client entry has no effect" do
      assert client_ip(@proxy, xff("10.0.0.9, 203.0.113.7"), @lan) == {203, 0, 113, 7}
    end

    test "a private address that is not in trusted_proxies is a client" do
      # The client on 10.0.0.77 sent the first entry.
      assert client_ip(@proxy, xff("198.51.100.9, 10.0.0.77"), @one) == {10, 0, 0, 77}
      assert client_ip(@proxy, xff("198.51.100.9, 127.0.0.1"), @one) == {127, 0, 0, 1}
      assert client_ip(@proxy, xff("198.51.100.9, 192.168.1.4"), @one) == {192, 168, 1, 4}
    end

    test "more than one X-Forwarded-For header is joined in the order of the request" do
      assert client_ip(@proxy, xff(["198.51.100.1", "203.0.113.7"]), @one) == {203, 0, 113, 7}
      assert client_ip(@proxy, xff(["203.0.113.7", "198.51.100.1"]), @one) == {198, 51, 100, 1}

      assert client_ip(@proxy, xff(["198.51.100.1, 203.0.113.7", "10.0.0.6"]), @lan) ==
               {203, 0, 113, 7}
    end

    test "spaces, tabs and no space around the comma" do
      for value <- ["198.51.100.1,203.0.113.7", " 198.51.100.1 ,\t 203.0.113.7 \t"] do
        assert client_ip(@proxy, xff(value), @one) == {203, 0, 113, 7}
      end
    end
  end

  describe "all entries are in trusted_proxies (rule 3)" do
    test "the client IP is the leftmost entry" do
      assert client_ip(@proxy, xff("10.0.0.4, 10.0.0.6"), @lan) == {10, 0, 0, 4}
      assert client_ip(@proxy, xff(["10.0.0.4", "10.0.0.6"]), @lan) == {10, 0, 0, 4}
    end
  end

  describe "no header or an entry that is not valid (rule 4) gives the TCP peer" do
    test "no X-Forwarded-For" do
      assert client_ip(@proxy, [], @one) == @proxy
    end

    # The left entry is valid and comes from the client: an implementation that
    # drops the bad entry takes it.
    for bad <- [
          "junk",
          "",
          " ",
          "unknown",
          "203.0.113.7:4711",
          "203.0.113.256",
          "203.0.113",
          "203.7",
          "3405803783",
          "0xcb.0.0x71.7",
          "0313.0.0161.07",
          "203.0.113.7/32",
          "203.0.113.7 203.0.113.8",
          "[2001:db8::7]",
          "2001:db8::7::1",
          "\"203.0.113.7\"",
          "for=203.0.113.7",
          <<0xFF, 0xFE>>,
          <<"203.0.113.7", 0>>
        ] do
      @bad bad

      test "the rightmost entry is #{inspect(bad)}" do
        assert client_ip(@proxy, xff("198.51.100.1, " <> @bad), @one) == @proxy
        assert client_ip(@proxy, xff(@bad), @one) == @proxy
      end

      test "the entry #{inspect(bad)} is left of a trusted entry" do
        assert client_ip(@proxy, xff("198.51.100.1, " <> @bad <> ", 10.0.0.6"), @lan) == @proxy
      end

      test "the entry #{inspect(bad)} is left of the client entry: no effect" do
        assert client_ip(@proxy, xff(@bad <> ", 203.0.113.7"), @one) == {203, 0, 113, 7}
      end
    end

    test "a short or octal form of a trusted address is not a trusted entry" do
      for entry <- ["10.6", "10.0.6", "012.0.0.6", "0xa.0.0.6"] do
        assert client_ip(@proxy, xff("198.51.100.1, " <> entry), @lan) == @proxy
      end
    end
  end

  describe "other forwarding headers have no effect (rule 5)" do
    @others [
      {"x-real-ip", "198.51.100.66"},
      {"x-client-ip", "198.51.100.66"},
      {"forwarded", "for=198.51.100.66"},
      {"cf-connecting-ip", "198.51.100.66"},
      {"true-client-ip", "198.51.100.66"},
      {"x-forwarded", "198.51.100.66"},
      {"x-cluster-client-ip", "198.51.100.66"}
    ]

    for {name, value} <- @others do
      @header {name, value}

      test "#{name}" do
        # An untrusted peer.
        assert client_ip({192, 0, 2, 1}, [@header], @one) == {192, 0, 2, 1}
        assert client_ip({127, 0, 0, 1}, [@header], []) == {127, 0, 0, 1}
        # A trusted peer, with and without X-Forwarded-For.
        assert client_ip(@proxy, [@header], @one) == @proxy

        for headers <- [[@header | xff("203.0.113.7")], xff("203.0.113.7") ++ [@header]] do
          assert client_ip(@proxy, headers, @one) == {203, 0, 113, 7}
        end
      end
    end
  end

  describe "CIDR match" do
    # The peer is trusted when the result is the header entry.
    defp trusted?(peer, cidr) do
      case client_ip(peer, xff("203.0.113.7"), [cidr]) do
        {203, 0, 113, 7} -> true
        ^peer -> false
      end
    end

    test "the first and the last address of a prefix that is not a full byte" do
      cidr = {{172, 16, 0, 0}, 12}
      assert trusted?({172, 16, 0, 0}, cidr)
      assert trusted?({172, 31, 255, 255}, cidr)
      refute trusted?({172, 15, 255, 255}, cidr)
      refute trusted?({172, 32, 0, 0}, cidr)

      assert trusted?({10, 0, 0, 5}, {{10, 0, 0, 4}, 31})
      refute trusted?({10, 0, 0, 6}, {{10, 0, 0, 4}, 31})
      assert trusted?({127, 255, 255, 255}, {{0, 0, 0, 0}, 1})
      refute trusted?({128, 0, 0, 0}, {{0, 0, 0, 0}, 1})
    end

    test "IPv6 prefixes" do
      cidr = {{0x2001, 0xDB8, 0x8000, 0, 0, 0, 0, 0}, 33}
      assert trusted?({0x2001, 0xDB8, 0xFFFF, 0, 0, 0, 0, 1}, cidr)
      refute trusted?({0x2001, 0xDB8, 0x7FFF, 0, 0, 0, 0, 1}, cidr)

      one = {{0xFD00, 0, 0, 0, 0, 0, 0, 5}, 128}
      assert trusted?({0xFD00, 0, 0, 0, 0, 0, 0, 5}, one)
      refute trusted?({0xFD00, 0, 0, 0, 0, 0, 0, 4}, one)
    end

    test "an IPv4 address is not in an IPv6 CIDR with the same first bits, and the reverse" do
      refute trusted?({10, 0, 0, 5}, {{0x0A00, 0, 0, 0, 0, 0, 0, 0}, 8})
      refute trusted?({0x0A00, 0, 0, 0, 0, 0, 0, 5}, {{10, 0, 0, 0}, 8})
      # ::/1 contains the mapped form of each IPv4 address.
      refute trusted?({10, 0, 0, 5}, {{0, 0, 0, 0, 0, 0, 0, 0}, 1})
    end

    test "each CIDR of the list counts" do
      trusted = [{{0xFD00, 0, 0, 0, 0, 0, 0, 0}, 8}, {{192, 0, 2, 0}, 24}, {{10, 0, 0, 5}, 32}]

      for peer <- [{10, 0, 0, 5}, {192, 0, 2, 200}, {0xFD12, 0, 0, 0, 0, 0, 0, 1}] do
        assert client_ip(peer, xff("203.0.113.7, 192.0.2.9, fd00::1"), trusted) ==
                 {203, 0, 113, 7}
      end
    end
  end

  describe "IPv6 and IPv4-mapped addresses" do
    @v6_client {0x2001, 0xDB8, 0, 0, 0, 0, 0, 7}

    test "an IPv6 client behind an IPv6 proxy" do
      assert client_ip(
               {0xFD00, 0, 0, 0, 0, 0, 0, 5},
               xff("198.51.100.1, 2001:db8::7"),
               [{{0xFD00, 0, 0, 0, 0, 0, 0, 0}, 8}]
             ) == @v6_client
    end

    test "all text forms of one IPv6 address give one client IP" do
      for form <- ["2001:db8::7", "2001:DB8::7", "2001:0db8:0:0:0:0:0:0007", "2001:db8::0.0.0.7"] do
        assert client_ip(@proxy, xff(form), @one) == @v6_client
      end
    end

    test "a mapped peer address matches the IPv4 CIDR (the endpoint listens on ::)" do
      # ::ffff:10.0.0.5
      peer = {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0005}
      assert client_ip(peer, xff("198.51.100.1, 203.0.113.7"), @one) == {203, 0, 113, 7}
    end

    test "a mapped peer address that is not trusted gives the IPv4 address" do
      # ::ffff:192.0.2.1
      peer = {0, 0, 0, 0, 0, 0xFFFF, 0xC000, 0x0201}
      assert client_ip(peer, xff("203.0.113.7"), @one) == {192, 0, 2, 1}
      assert client_ip(peer, xff("203.0.113.7"), []) == {192, 0, 2, 1}
    end

    test "a mapped entry is the IPv4 address, also for the trusted check" do
      for form <- ["::ffff:203.0.113.7", "::FFFF:cb00:7107"] do
        assert client_ip(@proxy, xff(form), @one) == {203, 0, 113, 7}
      end

      assert client_ip(@proxy, xff("203.0.113.7, ::ffff:10.0.0.6"), @lan) == {203, 0, 113, 7}
    end
  end
end
