defmodule MqttLensWeb.LiveSocketTest do
  @moduledoc """
  The /live LiveView socket (ml-66o): WebSocket only (long-poll off) and a
  WebSocket frame size limit of 64 KiB.

  Specs: features/web-security.md (Request limits: "WebSocket frame size" and
  "/live transport"), decisions/0002-websocket-not-sse.md,
  architecture/threat-model.md (T6).

  The tests use no WebSocket client dependency. A Bandit server on a free
  loopback port serves MqttLensWeb.Endpoint, and the test does the HTTP/1.1
  upgrade and the frames over :gen_tcp (RFC 6455).

  Frame size: the limit applies to the full frame on the wire (header, mask key
  and payload). This is how the server (Bandit) counts `max_frame_size`. A
  frame of 65 536 bytes is accepted, a frame of 65 537 bytes closes the socket.
  """
  use ExUnit.Case, async: true

  # Bandit logs the max_frame_size_exceeded close at the error level.
  @moduletag :capture_log

  import Bitwise
  import Phoenix.ConnTest

  alias MqttLensWeb.ConnCase

  @endpoint MqttLensWeb.Endpoint

  @max_frame_size 65_536
  # The limit of each read. A read ends at once when the data comes.
  @recv_timeout 5_000
  @warm_up_timeout 60_000
  @ws_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @origin "http://localhost"

  @endpoint_source "lib/mqtt_lens_web/endpoint.ex"
  @app_js "assets/js/app.js"

  # ExUnit runs the async modules while Mix compiles the other test files. The
  # first page request then waits for the code server for each module that it
  # loads, and that took more than 5 s under load (ml-miu). One connection here
  # loads the modules before the limits of the tests: the page, the upgrade, a
  # reply and the close for the frame size. The tests check the frame results.
  setup_all do
    ws = connect!(start_server!(), @warm_up_timeout)

    send_frame!(ws, encode_frame(heartbeat("0", 0)))
    _ = recv_frame(ws, @warm_up_timeout)

    _ = :gen_tcp.send(ws.socket, heartbeat_frame("0", @max_frame_size + 1))
    _ = recv_frame(ws, @warm_up_timeout)

    :gen_tcp.close(ws.socket)
  end

  describe "/live socket config (criteria 2 and 4)" do
    test "the websocket options contain max_frame_size: 65536" do
      websocket = live_socket_opts() |> Keyword.get(:websocket)

      assert is_list(websocket), "the /live socket must have websocket options"
      assert Keyword.get(websocket, :max_frame_size) == @max_frame_size
    end

    test "the websocket options keep connect_info with the session" do
      websocket = live_socket_opts() |> Keyword.get(:websocket)
      connect_info = Keyword.get(websocket, :connect_info, [])

      assert {:session, {MqttLensWeb.Endpoint, :session_options, []}} in connect_info
    end

    test "the /live socket has no longpoll option" do
      opts = live_socket_opts()

      refute Keyword.has_key?(opts, :longpoll),
             "the /live socket must not have a longpoll option, got: #{inspect(opts[:longpoll])}"
    end

    test "endpoint.ex has no longpoll option" do
      source = File.read!(@endpoint_source)

      refute source =~ ~r/\blongpoll\s*:/, "#{@endpoint_source} must not set longpoll:"
    end

    test "app.js has no longPollFallbackMs and no longpoll setting" do
      code = @app_js |> File.read!() |> strip_js_comments()

      refute code =~ "longPollFallbackMs", "#{@app_js} must not set longPollFallbackMs"
      refute code =~ ~r/longpoll/i, "#{@app_js} must not have a longpoll setting or transport"
    end
  end

  describe "/live/longpoll (criterion 3)" do
    for method <- [:get, :post] do
      @method method

      test "#{String.upcase(to_string(method))} /live/longpoll gets no long-poll session" do
        {status, body} = longpoll_request(@method)

        refute status == 200 and body =~ "token",
               "expected no long-poll session, got #{status}: #{inspect(body)}"

        assert status == 404, "expected 404, got #{status}: #{inspect(body)}"
      end
    end
  end

  describe "/live/websocket over a real connection (criteria 1 and 5)" do
    setup do
      %{port: start_server!()}
    end

    test "connect with a valid session, CSRF token and origin works", %{port: port} do
      ws = connect!(port)

      send_frame!(ws, encode_frame(heartbeat("1", 0)))

      assert {:ok, {:text, reply}, _ws} = recv_frame(ws)
      assert [nil, "1", "phoenix", "phx_reply", %{"status" => "ok"}] = Jason.decode!(reply)
    end

    test "a small frame does not close the socket", %{port: port} do
      ws = connect!(port)

      send_frame!(ws, encode_frame(heartbeat("2", 100)))

      assert {:ok, {:text, reply}, _ws} = recv_frame(ws)
      assert [nil, "2", "phoenix", "phx_reply", _] = Jason.decode!(reply)
    end

    test "a frame of exactly 64 KiB does not close the socket", %{port: port} do
      ws = connect!(port)
      frame = heartbeat_frame("3", @max_frame_size)

      assert byte_size(frame) == @max_frame_size
      send_frame!(ws, frame)

      assert {:ok, {:text, reply}, ws} = recv_frame(ws)
      assert [nil, "3", "phoenix", "phx_reply", %{"status" => "ok"}] = Jason.decode!(reply)

      # The socket is still open after the frame.
      send_frame!(ws, encode_frame(heartbeat("4", 0)))
      assert {:ok, {:text, reply}, _ws} = recv_frame(ws)
      assert [nil, "4", "phoenix", "phx_reply", _] = Jason.decode!(reply)
    end

    test "a frame of 64 KiB + 1 byte closes the socket", %{port: port} do
      ws = connect!(port)
      frame = heartbeat_frame("5", @max_frame_size + 1)

      assert byte_size(frame) == @max_frame_size + 1
      _ = :gen_tcp.send(ws.socket, frame)

      assert_closed_for_size(ws)
    end

    test "a frame with a payload of 64 KiB + 1 byte closes the socket", %{port: port} do
      ws = connect!(port)
      payload = heartbeat_payload("6", @max_frame_size + 1)

      assert byte_size(payload) == @max_frame_size + 1
      _ = :gen_tcp.send(ws.socket, encode_frame(payload))

      assert_closed_for_size(ws)
    end
  end

  # -- config helpers ---------------------------------------------------------

  defp live_socket_opts do
    sockets = MqttLensWeb.Endpoint.__sockets__()

    # The socket with the login check (ml-40j.9), not the open Phoenix.LiveView.Socket.
    assert {"/live", MqttLensWeb.LiveSocket, opts} =
             List.keyfind(sockets, "/live", 0),
           "no /live socket in #{inspect(sockets)}"

    opts
  end

  defp strip_js_comments(code) do
    code
    |> String.replace(~r{/\*.*?\*/}s, "")
    |> String.replace(~r{(^|[^:])//[^\n]*}, "\\1")
  end

  defp longpoll_request(method) do
    conn =
      build_conn()
      |> Plug.Conn.put_req_header("origin", @origin)

    conn = dispatch(conn, @endpoint, method, "/live/longpoll?vsn=2.0.0", nil)
    {conn.status, conn.resp_body}
  rescue
    exception -> {Plug.Exception.status(exception), Exception.message(exception)}
  end

  # -- HTTP/1.1 helpers -------------------------------------------------------

  defp start_server! do
    {:ok, server} =
      start_supervised(
        {Bandit,
         plug: MqttLensWeb.Endpoint, scheme: :http, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp tcp_connect!(port) do
    {:ok, socket} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: 0], @recv_timeout)

    socket
  end

  # The cookie of a new login. The /live socket needs a valid session (ml-40j.9). An own
  # `sub` for each login: a sixth session of one `sub` would delete the oldest one.
  defp login_cookie do
    token = ConnCase.create_session!(%{sub: "live-socket-#{System.unique_integer([:positive])}"})

    options = MqttLensWeb.Endpoint.session_options()

    # No page is rendered here, so the cookie has no CSRF token yet.
    conn =
      Enum.reduce(
        ConnCase.session_for(token),
        :get
        |> Plug.Test.conn("/")
        |> Map.put(:secret_key_base, MqttLensWeb.Endpoint.config(:secret_key_base))
        |> Plug.Session.call(Plug.Session.init(options))
        |> Plug.Conn.fetch_session(),
        fn {key, value}, conn -> Plug.Conn.put_session(conn, key, value) end
      )

    conn = Plug.Conn.send_resp(conn, 200, "")
    "#{options[:key]}=#{conn.resp_cookies[options[:key]].value}"
  end

  # A GET /login with a login gives the session cookie and the CSRF token of that session.
  defp session_and_csrf!(port, timeout) do
    socket = tcp_connect!(port)

    :ok =
      :gen_tcp.send(socket, [
        "GET /login HTTP/1.1\r\n",
        "host: localhost:#{port}\r\n",
        "accept: text/html\r\n",
        "cookie: #{login_cookie()}\r\n",
        "connection: close\r\n\r\n"
      ])

    response = recv_all(socket, "", timeout)
    :gen_tcp.close(socket)

    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    assert head =~ ~r{\AHTTP/1\.1 200}, "GET /login failed: #{head}"

    cookie =
      head
      |> String.split("\r\n")
      |> Enum.flat_map(fn line ->
        case Regex.run(~r/\Aset-cookie:\s*([^;]+)/i, line) do
          [_, pair] -> [pair]
          nil -> []
        end
      end)
      |> Enum.join("; ")

    assert cookie != "", "GET /login set no session cookie"

    assert [_, csrf] = Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, body),
           "GET /login has no csrf-token meta tag"

    {cookie, csrf}
  end

  defp recv_all(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} -> recv_all(socket, acc <> data, timeout)
      {:error, :closed} -> acc
    end
  end

  defp connect!(port, timeout \\ @recv_timeout) do
    {cookie, csrf} = session_and_csrf!(port, timeout)
    socket = tcp_connect!(port)
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    query = URI.encode_query(%{"vsn" => "2.0.0", "_csrf_token" => csrf})

    :ok =
      :gen_tcp.send(socket, [
        "GET /live/websocket?#{query} HTTP/1.1\r\n",
        "host: localhost:#{port}\r\n",
        "upgrade: websocket\r\n",
        "connection: Upgrade\r\n",
        "sec-websocket-key: #{key}\r\n",
        "sec-websocket-version: 13\r\n",
        "origin: #{@origin}\r\n",
        "cookie: #{cookie}\r\n\r\n"
      ])

    {head, rest} = recv_head(socket, "", timeout)
    assert head =~ ~r{\AHTTP/1\.1 101}, "WebSocket upgrade failed: #{head}"

    accept = Base.encode64(:crypto.hash(:sha, key <> @ws_guid))
    assert head =~ ~r/sec-websocket-accept:\s*#{Regex.escape(accept)}/i

    %{socket: socket, buffer: rest}
  end

  defp recv_head(socket, acc, timeout) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, timeout)
        recv_head(socket, acc <> data, timeout)
    end
  end

  # -- WebSocket frame helpers (RFC 6455) ---------------------------------------

  defp heartbeat(ref, pad) do
    Jason.encode!([nil, ref, "phoenix", "heartbeat", %{"pad" => String.duplicate("a", pad)}])
  end

  # A heartbeat message whose JSON text has exactly `size` bytes.
  defp heartbeat_payload(ref, size) do
    base = byte_size(heartbeat(ref, 0))
    payload = heartbeat(ref, size - base)
    assert byte_size(payload) == size
    payload
  end

  # A client frame (header, mask key and payload) of exactly `size` bytes.
  defp heartbeat_frame(ref, size) do
    header_size = if size - 8 > 65_535, do: 14, else: 8
    frame = encode_frame(heartbeat_payload(ref, size - header_size))
    assert byte_size(frame) == size
    frame
  end

  defp encode_frame(payload) do
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(payload)

    length_bits =
      cond do
        len <= 125 -> <<1::1, len::7>>
        len <= 65_535 -> <<1::1, 126::7, len::16>>
        true -> <<1::1, 127::7, len::64>>
      end

    <<1::1, 0::3, 1::4, length_bits::bitstring, mask::binary, apply_mask(payload, mask)::binary>>
  end

  defp apply_mask(payload, <<m1, m2, m3, m4>>) do
    mask = {m1, m2, m3, m4}

    payload
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {byte, index} -> bxor(byte, elem(mask, rem(index, 4))) end)
    |> :binary.list_to_bin()
  end

  defp send_frame!(ws, frame), do: :ok = :gen_tcp.send(ws.socket, frame)

  # Reads the next server frame. The server does not mask its frames.
  defp recv_frame(%{socket: socket, buffer: buffer} = ws, timeout \\ @recv_timeout) do
    case decode_frame(buffer) do
      {:ok, frame, rest} ->
        {:ok, frame, %{ws | buffer: rest}}

      :more ->
        case :gen_tcp.recv(socket, 0, timeout) do
          {:ok, data} -> recv_frame(%{ws | buffer: buffer <> data}, timeout)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp decode_frame(<<_fin::1, _rsv::3, opcode::4, 0::1, 127::7, len::64, rest::binary>>),
    do: take_payload(opcode, len, rest)

  defp decode_frame(<<_fin::1, _rsv::3, opcode::4, 0::1, 126::7, len::16, rest::binary>>),
    do: take_payload(opcode, len, rest)

  defp decode_frame(<<_fin::1, _rsv::3, opcode::4, 0::1, len::7, rest::binary>>)
       when len <= 125,
       do: take_payload(opcode, len, rest)

  defp decode_frame(_buffer), do: :more

  defp take_payload(opcode, len, rest) when byte_size(rest) >= len do
    <<payload::binary-size(^len), rest::binary>> = rest
    {:ok, {opcode_name(opcode), payload}, rest}
  end

  defp take_payload(_opcode, _len, _rest), do: :more

  defp opcode_name(1), do: :text
  defp opcode_name(2), do: :binary
  defp opcode_name(8), do: :close
  defp opcode_name(9), do: :ping
  defp opcode_name(10), do: :pong
  defp opcode_name(other), do: {:opcode, other}

  # The server closes the socket for the frame size: a close frame with code
  # 1009 (message too big), or the TCP connection ends before the client can
  # read the close frame. A reply or a timeout is a failure.
  defp assert_closed_for_size(ws) do
    case recv_frame(ws) do
      {:ok, {:close, <<code::16, _reason::binary>>}, _ws} ->
        assert code == 1009, "expected close code 1009 (message too big), got #{code}"

      {:error, reason} when reason in [:closed, :econnreset] ->
        :ok

      {:error, :timeout} ->
        flunk("the socket stayed open after a frame over #{@max_frame_size} bytes (no close)")

      {:ok, frame, _ws} ->
        flunk(
          "the socket stayed open after a frame over #{@max_frame_size} bytes, got " <>
            inspect(frame, limit: 5, printable_limit: 120)
        )
    end
  end
end
