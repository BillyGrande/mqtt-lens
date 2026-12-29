defmodule MqttLens.FakeMqttServer do
  @moduledoc """
  A small MQTT server on 127.0.0.1 for the tests of the real MQTT library (ml-orl.5).

  It accepts each connection, answers a CONNECT with a CONNACK that has the code 0, and answers
  nothing else. Start it with `start_supervised!({FakeMqttServer, test_pid: self()})`. Options:
  `:version` (`5` by default, or `4` for MQTT 3.1.1) and `:tls` (the server options of
  `tls_files!/1`).

  The test process gets `{:mqtt_server, :packet, conn, packet}` with the bytes of each packet
  and `{:mqtt_server, :closed, conn}` for the end of a connection. `conn` is a process:
  `send_raw/2` gives it bytes for the client, and `close/1` closes the connection.
  """

  use GenServer

  @listen [:binary, active: false, packet: :raw, reuseaddr: true, ip: {127, 0, 0, 1}]
  @connect 1

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The TCP port of the server."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(server), do: GenServer.call(server, :port)

  @doc "Send bytes to the client."
  @spec send_raw(pid(), binary()) :: :ok
  def send_raw(conn, bytes) do
    send(conn, {:send_raw, bytes})
    :ok
  end

  @doc "Close the connection."
  @spec close(pid()) :: :ok
  def close(conn) do
    send(conn, :close)
    :ok
  end

  @doc "The MQTT packet type (1 is CONNECT, 3 is PUBLISH, 8 is SUBSCRIBE)."
  @spec type(binary()) :: 0..15
  def type(<<type::4, _flags::4, _rest::binary>>), do: type

  @doc """
  Make a root certificate and a server certificate for `localhost`. Returns the `:tls` option of
  the server and the path of the PEM file with the root certificate, in `dir`.
  """
  @spec tls_files!(Path.t()) :: {keyword(), Path.t()}
  def tls_files!(dir) do
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
    # The default digest of OTP is SHA-1, which TLS 1.2 and 1.3 do not accept by default.
    cert = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: cert, intermediates: [], peer: [extensions: [san]] ++ cert}
    client = %{root: cert, intermediates: [], peer: cert}

    %{server_config: server, client_config: trust} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: client})

    path = Path.join(dir, "ca.pem")
    entries = for der <- trust[:cacerts], do: {:Certificate, der, :not_encrypted}
    File.write!(path, :public_key.pem_encode(entries))
    {Keyword.take(server, [:cert, :key]), path}
  end

  # --- server -----------------------------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok, listener} = :gen_tcp.listen(0, @listen)
    {:ok, port} = :inet.port(listener)

    conn = %{
      listener: listener,
      server: self(),
      test_pid: Keyword.fetch!(opts, :test_pid),
      version: Keyword.get(opts, :version, 5),
      tls: Keyword.get(opts, :tls)
    }

    accept(conn)
    {:ok, %{port: port, conn: conn}}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  @impl true
  def handle_info(:accepted, state) do
    accept(state.conn)
    {:noreply, state}
  end

  defp accept(conn), do: spawn_link(fn -> run(conn) end)

  # --- one connection: this process accepts it and owns its socket ------------------------

  defp run(conn) do
    case :gen_tcp.accept(conn.listener) do
      {:ok, tcp} ->
        send(conn.server, :accepted)
        handshake(conn, tcp)

      {:error, _reason} ->
        :ok
    end
  end

  defp handshake(%{tls: nil} = conn, tcp) do
    _ = :inet.setopts(tcp, active: true)
    loop(conn, {:gen_tcp, tcp}, "")
  end

  defp handshake(%{tls: tls} = conn, tcp) do
    case :ssl.handshake(tcp, tls, 5_000) do
      {:ok, socket} ->
        _ = :ssl.setopts(socket, active: true)
        loop(conn, {:ssl, socket}, "")

      {:error, _reason} ->
        closed(conn)
    end
  end

  defp loop(conn, {module, socket} = transport, buffer) do
    receive do
      {kind, _socket, data} when kind in [:tcp, :ssl] ->
        loop(conn, transport, packets(conn, transport, buffer <> data))

      {:send_raw, bytes} ->
        _ = module.send(socket, bytes)
        loop(conn, transport, buffer)

      :close ->
        _ = module.close(socket)
        closed(conn)

      {kind, _socket} when kind in [:tcp_closed, :ssl_closed] ->
        closed(conn)

      {kind, _socket, _reason} when kind in [:tcp_error, :ssl_error] ->
        closed(conn)
    end
  end

  defp closed(conn), do: send(conn.test_pid, {:mqtt_server, :closed, self()})

  defp packets(conn, {module, socket} = transport, buffer) do
    case split(buffer) do
      {packet, rest} ->
        send(conn.test_pid, {:mqtt_server, :packet, self(), packet})
        if type(packet) == @connect, do: module.send(socket, connack(conn.version))
        packets(conn, transport, rest)

      :more ->
        buffer
    end
  end

  defp connack(4), do: <<0x20, 2, 0, 0>>
  defp connack(5), do: <<0x20, 3, 0, 0, 0>>

  # The first packet of the buffer: 1 byte, the length as a variable byte integer, the body.
  defp split(<<_first, rest::binary>> = buffer) do
    with {size, digits} <- length_of(rest, 0, 0),
         total = 1 + digits + size,
         true <- byte_size(buffer) >= total do
      <<packet::binary-size(^total), more::binary>> = buffer
      {packet, more}
    else
      _ -> :more
    end
  end

  defp split(""), do: :more

  defp length_of(<<1::1, low::7, rest::binary>>, acc, digits),
    do: length_of(rest, acc + low * Integer.pow(128, digits), digits + 1)

  defp length_of(<<0::1, low::7, _rest::binary>>, acc, digits),
    do: {acc + low * Integer.pow(128, digits), digits + 1}

  defp length_of("", _acc, _digits), do: :more
end
