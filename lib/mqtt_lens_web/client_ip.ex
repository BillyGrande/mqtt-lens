defmodule MqttLensWeb.ClientIp do
  @moduledoc """
  The client IP of a request (features/web-security.md, "Request limits",
  "Client IP selection"; threat model T2).

  `X-Forwarded-For` is the only forwarding header that is read, and only when
  the TCP peer is in the trusted proxy CIDRs. IPv4-mapped IPv6 addresses
  (`::ffff:a.b.c.d`) count as the IPv4 address, because the endpoint listens on
  `::`.
  """
  import Bitwise

  @typedoc "A network: the address and the prefix length."
  @type cidr :: {:inet.ip_address(), non_neg_integer()}

  @doc """
  The client IP of `conn`. `conn.remote_ip` must still be the TCP peer address.
  `trusted_proxies` is the checked list of `MqttLens.Config.load!/2`.
  """
  @spec client_ip(Plug.Conn.t(), [cidr()]) :: :inet.ip_address()
  def client_ip(%Plug.Conn{} = conn, trusted_proxies) do
    peer = unmap(conn.remote_ip)

    if trusted?(peer, trusted_proxies),
      do: forwarded_ip(conn, trusted_proxies) || peer,
      else: peer
  end

  # nil when there is no header or the selected entry is not an IP address.
  defp forwarded_ip(conn, trusted_proxies) do
    case Plug.Conn.get_req_header(conn, "x-forwarded-for") do
      [] ->
        nil

      values ->
        values
        |> Enum.join(",")
        |> :binary.split(",", [:global])
        |> Enum.reverse()
        |> select(trusted_proxies)
    end
  end

  # The entries are from right to left. Entries left of the selected one come
  # from the client and are not read. If all are trusted, the leftmost wins.
  defp select([entry | left], trusted_proxies) do
    ip = parse(entry)

    if ip != nil and left != [] and trusted?(ip, trusted_proxies),
      do: select(left, trusted_proxies),
      else: ip
  end

  # The header has client bytes: they are not always UTF-8, so no String function.
  defp parse(entry) do
    chars =
      entry
      |> :binary.bin_to_list()
      |> trim_left()
      |> Enum.reverse()
      |> trim_left()
      |> Enum.reverse()

    case :inet.parse_strict_address(chars) do
      {:ok, ip} -> unmap(ip)
      {:error, _} -> nil
    end
  end

  defp trim_left(chars), do: Enum.drop_while(chars, &(&1 in [?\s, ?\t]))

  defp unmap({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: {high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF}

  defp unmap(ip), do: ip

  defp trusted?(ip, cidrs), do: Enum.any?(cidrs, &member?(ip, &1))

  # An IPv4 address is never in an IPv6 network, and the reverse.
  defp member?(ip, {network, prefix}) when tuple_size(ip) == tuple_size(network) do
    <<head::bitstring-size(^prefix), _::bitstring>> = to_bits(network)
    match?(<<^head::bitstring-size(^prefix), _::bitstring>>, to_bits(ip))
  end

  defp member?(_ip, _cidr), do: false

  defp to_bits({a, b, c, d}), do: <<a, b, c, d>>

  defp to_bits(ip),
    do: for(part <- Tuple.to_list(ip), into: <<>>, do: <<part::16>>)
end
