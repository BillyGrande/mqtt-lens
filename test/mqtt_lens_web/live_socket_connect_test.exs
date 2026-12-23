defmodule MqttLensWeb.LiveSocketConnectTest do
  @moduledoc """
  The connect of the /live socket and the limits of the public endpoint (ml-40j.9).

  Specs: features/web-security.md ("Request limits", "Cross-site protection (T9)"),
  features/sessions.md ("Socket lifetime (T12)"), architecture/threat-model.md (T6, T9).

  Contract under test:

    * The socket module is `MqttLensWeb.LiveSocket`. The upgrade of /live/websocket gets
      HTTP 403, and no WebSocket process starts, when the request has no valid login
      session in its cookie. A request with no Origin header gets the same check.
    * The check does not change the last activity of the session, makes no atom from input
      and logs no cookie or session value.
    * A message in fragments has at most 65 536 bytes. A larger message closes the socket
      with code 1009, also when its last frame never comes.
    * The public endpoint has a limit on its connections in total. 200 sockets always have
      room. The ops endpoint (port 9090) still answers when the public endpoint is full.

  Each test starts a real Bandit server with the `http` options of the prod config of the
  endpoint (config/config.exs, config/prod.exs and config/runtime.exs), on a free loopback
  port. Phoenix accepts no `max_fragmented_message_size` in the `websocket` options of a
  socket, so the limit must come from `websocket_options` in these `http` options. The
  client is :gen_tcp (HTTP/1.1 and RFC 6455), as in live_socket_test.exs.

  Not async: the tests replace the registered process `MqttLens.Auth.Sessions`, change the
  log level, and count atoms and WebSocket processes of the whole node.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias MqttLens.Auth.Sessions
  alias MqttLensWeb.Endpoint

  # Bandit logs the close of an oversize message at the error level.
  @moduletag :capture_log

  @root Path.expand("../..", __DIR__)
  @fixtures Path.join(@root, "test/support/image")

  @cookie "__Host-mlens"
  @origin "http://localhost"
  @timeout 5_000
  @idle 30 * 60_000
  @absolute 8 * 60 * 60_000

  @max_message 65_536
  # The largest payload of one masked frame within max_frame_size (8 bytes of header).
  @max_fragment 65_528

  # LiveView sockets in total (features/web-security.md, "Request limits").
  @live_sockets 200
  # A socket that holds one message and one frame at the limits uses about 260 KB. So 1 000
  # connections use about 260 MB. With 2 x byte_budget (512 MiB) and the VM, this is the
  # most that the memory limit of 1 GiB permits.
  @most_connections 1_000

  setup_all do
    dir = Path.join(System.tmp_dir!(), "ml-connect-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    config = prod_config(dir)

    %{
      http: http_options(config, Endpoint),
      ops_http: http_options(config, MqttLensWeb.OpsEndpoint)
    }
  end

  setup %{http: http} do
    clock = start_test_sessions()
    server = start_server!(Endpoint, http)
    %{clock: clock, server: server, port: port(server)}
  end

  describe "the size of a message in fragments (criterion 1)" do
    setup %{port: port} do
      %{ws: connect!(port, login())}
    end

    test "a message of exactly 65 536 bytes in fragments gets a reply", %{ws: ws} do
      send_fragments!(ws, heartbeat("1", @max_message))
      assert {[nil, "1", "phoenix", "phx_reply", %{"status" => "ok"}], ws} = recv_json!(ws)

      # The count starts again with the next message.
      send_fragments!(ws, heartbeat("2", @max_message))
      assert {[nil, "2", "phoenix", "phx_reply", %{"status" => "ok"}], _ws} = recv_json!(ws)
    end

    test "a message of 65 537 bytes in fragments closes the socket", %{ws: ws} do
      send_fragments!(ws, heartbeat("1", @max_message + 1))
      assert_closed_for_size(ws)
    end

    for {name, opcode} <- [text: 1, binary: 2] do
      @opcode opcode

      test "a #{name} message with no last frame closes the socket at the limit", %{
        ws: ws,
        server: server
      } do
        assert [_one] = connections(server)

        # No frame has the FIN bit, so the server never gets a complete message.
        send!(ws, frame(0, @opcode, String.duplicate("a", 40_000)))
        send!(ws, frame(0, 0, String.duplicate("a", 40_000)))

        assert_closed_for_size(ws)
        # The process that held the bytes is gone.
        wait_until(fn -> connections(server) == [] end)
      end
    end

    test "small fragments count too", %{ws: ws} do
      send!(ws, frame(0, 1, "a"))
      chunk = for _ <- 1..656, do: frame(0, 0, String.duplicate("a", 100))
      send!(ws, chunk)

      assert_closed_for_size(ws)
    end
  end

  describe "an upgrade with no valid login session (criterion 2)" do
    # Each case gives {cookie value or nil, csrf token}. The CSRF token is correct for each
    # readable cookie, so only the session can be the reason of the refusal.
    @refused [
      no_cookie: "no session cookie",
      empty_cookie: "an empty cookie",
      garbage: "a cookie that is not a session",
      changed: "a changed cookie",
      other_key: "a cookie of an other secret_key_base",
      no_token: "the cookie of the login page (no login)",
      not_binary: "a token that is not a string",
      unknown: "a token that the server does not know",
      deleted: "the token of a deleted session",
      idle: "a session after the idle timeout",
      absolute: "a session after the absolute timeout"
    ]

    for {kind, name} <- @refused, {origin, with} <- [{@origin, "an"}, {nil, "no"}] do
      @kind kind
      @request_origin origin

      test "#{name}, #{with} Origin header: 403 and no WebSocket process", %{
        port: port,
        clock: clock
      } do
        watch_websockets()
        {cookie, csrf} = refused_login(@kind, clock)

        assert upgrade(port, cookie, csrf, origin: @request_origin).status == 403
        refute_receive {:websocket_started, _pid}, 50
      end
    end

    test "a valid session with no CSRF token or a wrong one gets 403", %{port: port} do
      watch_websockets()
      {cookie, _csrf} = login()
      {_other_cookie, other_csrf} = login()

      assert upgrade(port, cookie, nil).status == 403
      assert upgrade(port, cookie, other_csrf).status == 403
      refute_receive {:websocket_started, _pid}, 50
    end

    test "a valid session with an other Origin gets 403", %{port: port} do
      watch_websockets()
      {cookie, csrf} = login()

      assert upgrade(port, cookie, csrf, origin: "https://other.example").status == 403
      refute_receive {:websocket_started, _pid}, 50
    end

    test "control: a valid session starts one WebSocket process", %{port: port} do
      watch_websockets()
      _ws = connect!(port, login())

      assert_receive {:websocket_started, _pid}, @timeout
    end
  end

  describe "an upgrade with a valid session (criterion 3)" do
    test "the page joins its LiveView over the socket, also after a reconnect", %{port: port} do
      {cookie, csrf} = login()
      page = get!(port, "/", cookie)
      assert page.status == 200

      for _ <- 1..2 do
        ws = connect!(port, {cookie, csrf})
        assert {%{"status" => "ok", "response" => response}, ws} = join!(ws, page.body, csrf)
        assert inspect(response, printable_limit: :infinity, limit: :infinity) =~ "Alice"
        :gen_tcp.close(ws.socket)
      end
    end

    test "the end of the session closes the socket, and the next connect gets 403", %{port: port} do
      token = create_session!()
      {cookie, csrf} = login = cookie(session_for(token))
      ws = connect!(port, login)

      :ok = Sessions.delete(token)

      assert_closed(ws)
      assert upgrade(port, cookie, csrf).status == 403
    end

    # The server side of criterion 4: a page that loads again after the refusal gets /login.
    test "after a refused connect, GET / with the same cookie goes to /login", %{
      port: port,
      clock: clock
    } do
      {cookie, csrf} = login()
      set_time(clock, t0() + @idle)

      assert upgrade(port, cookie, csrf).status == 403

      page = get!(port, "/", cookie)
      assert page.status == 302
      assert page.head =~ ~r{^location: /login\r?$}im
    end
  end

  describe "the connection limit of the public endpoint (criterion 5)" do
    test "the prod config has a total between 200 sockets and the memory limit", %{http: http} do
      total = max_connections(http)

      assert total > @live_sockets, "no room for HTTP requests next to 200 sockets"

      assert total <= @most_connections,
             "#{inspect(total)} connections do not fit in the memory limit of 1 GiB"
    end

    # ThousandIsland counts for each acceptor. An acceptor that is full keeps a new connection
    # for some seconds and then closes it, also when an other acceptor has room. So 200
    # sockets have room in each case only when one acceptor has room for all of them.
    test "one acceptor has room for 200 sockets and for HTTP requests", %{http: http} do
      options = Keyword.get(http, :thousand_island_options, [])
      connections = Keyword.get(options, :num_connections, 16_384)

      assert connections > @live_sockets,
             "num_connections is #{inspect(connections)} for each acceptor"
    end

    test "a request gets an answer while 200 connections are open", %{port: port} do
      for _ <- 1..@live_sockets, do: open_served!(port)

      assert get!(port, "/login", nil).status == 200
    end

    test "a full public endpoint starts no more connections and does not stop the ops port", %{
      http: http,
      ops_http: ops_http,
      server: server,
      port: port
    } do
      total = max_connections(http)
      # Do not open connections with no end when the limit is missing.
      assert total <= @most_connections, "the endpoint has no useful limit: #{inspect(total)}"

      for _ <- 1..(total + 50), do: tcp_connect!(port)
      wait_until(fn -> length(connections(server)) == total end)
      Process.sleep(200)
      assert length(connections(server)) == total

      ops = start_server!(MqttLensWeb.OpsEndpoint, ops_http)
      assert get!(port(ops), "/healthz", nil).status == 200
    end
  end

  describe "the connect check (criterion 6)" do
    test "it does not move the idle time of the session", %{port: port, clock: clock} do
      token = create_session!()
      {cookie, csrf} = login = cookie(session_for(token))

      set_time(clock, t0() + @idle - 1)
      _ws = connect!(port, login)
      {:ok, session} = Sessions.lookup(token)
      assert session.last_active_at == t0()

      set_time(clock, t0() + @idle)
      assert upgrade(port, cookie, csrf).status == 403
    end

    test "it makes no atom from input", %{port: port} do
      request = fn n ->
        id = "ml40j9x#{n}x#{System.unique_integer([:positive])}"
        session = %{"session_token" => id, "k-#{id}" => id, "live_socket_id" => "s-#{id}"}
        {cookie, csrf} = cookie(session)

        upgrade(port, cookie, csrf,
          params: %{"p-#{id}" => "v-#{id}"},
          headers: ["x-#{id}: #{id}\r\n"]
        )
      end

      # The first requests load modules.
      for n <- 1..20, do: request.(n)
      before = :erlang.system_info(:atom_count)
      for n <- 21..220, do: assert(request.(n).status == 403)

      assert :erlang.system_info(:atom_count) - before < 50
    end

    test "it writes no cookie and no session value to the log", %{port: port, clock: clock} do
      token = create_session!()
      {cookie, csrf} = login = cookie(session_for(token))
      {unknown_cookie, unknown_csrf} = refused_login(:unknown, clock)
      "sessions:" <> hash = socket_id(token)

      log =
        capture_debug_log(fn ->
          _ws = connect!(port, login)
          upgrade(port, unknown_cookie, unknown_csrf)
          set_time(clock, t0() + @idle)
          assert upgrade(port, cookie, csrf).status == 403
        end)

      # Control: the log has the lines of the requests.
      assert log =~ "/live/websocket" or log =~ "LiveSocket"

      secrets = [
        cookie: cookie,
        unknown_cookie: unknown_cookie,
        token: token,
        token_hash: hash,
        csrf_token: csrf,
        unknown_csrf_token: unknown_csrf,
        sub: "user-1",
        email: "alice@example.org"
      ]

      for {name, value} <- secrets do
        refute String.contains?(String.downcase(log), String.downcase(value)),
               "the log has the #{name}"
      end
    end
  end

  # --- prod config -------------------------------------------------------------

  # The merged prod config, as a release reads it. The settings are the example files of the
  # image test (fake values).
  defp prod_config(dir) do
    secrets = Path.join(@fixtures, "secrets")
    toml = Path.join(dir, "mqtt-lens.toml")

    settings =
      @fixtures
      |> Path.join("mqtt-lens.toml")
      |> File.read!()
      |> String.replace("/run/secrets/mqtt-lens", secrets)

    File.write!(toml, settings)

    vars = %{
      "MQTT_LENS_CONFIG" => toml,
      "MQTT_LENS_SECRETS_DIR" => secrets,
      "PHX_SERVER" => nil,
      "PORT" => nil
    }

    saved = Map.new(vars, fn {name, _value} -> {name, System.get_env(name)} end)

    try do
      System.put_env(vars)
      base = Config.Reader.read!(Path.join(@root, "config/config.exs"), env: :prod)
      runtime = Path.join(@root, "config/runtime.exs")
      Config.Reader.merge(base, Config.Reader.read!(runtime, env: :prod))
    after
      System.put_env(saved)
    end
  end

  defp http_options(config, endpoint) do
    options = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(endpoint)
    Keyword.fetch!(options, :http)
  end

  # ThousandIsland counts the connections for each acceptor. The defaults are its own.
  defp max_connections(http) do
    options = Keyword.get(http, :thousand_island_options, [])
    acceptors = Keyword.get(options, :num_acceptors, 100)

    case Keyword.get(options, :num_connections, 16_384) do
      :infinity -> :infinity
      connections -> acceptors * connections
    end
  end

  # --- server ------------------------------------------------------------------

  defp start_server!(endpoint, http) do
    options =
      Keyword.merge(http, plug: endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false)

    start_supervised!(Supervisor.child_spec({Bandit, options}, id: {endpoint, :server}))
  end

  defp port(server) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp connections(server) do
    {:ok, pids} = ThousandIsland.connection_pids(server)
    pids
  end

  # Each WebSocket process of Bandit sends this event when it starts.
  defp watch_websockets do
    test = self()
    id = {__MODULE__, make_ref()}
    event = [:bandit, :websocket, :start]

    :ok =
      :telemetry.attach(
        id,
        event,
        fn _event, _measurements, _meta, _config ->
          send(test, {:websocket_started, self()})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp capture_debug_log(fun) do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)
    capture_log([level: :debug], fun)
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("the condition is not true after 2 s")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  # --- cookies -----------------------------------------------------------------

  # The cookie value and the CSRF token of a new login.
  defp login, do: cookie(session_for(create_session!()))

  # The cookie that the endpoint writes for `session`, with a CSRF token in it.
  defp cookie(session, secret_key_base \\ Endpoint.config(:secret_key_base)) do
    # delete_csrf_token/0 drops the CSRF state of the process only after load_state/2.
    # Without it, all cookies of one test have the same state and accept the same tokens.
    Plug.CSRFProtection.load_state(secret_key_base, nil)
    Plug.CSRFProtection.delete_csrf_token()
    csrf = Plug.CSRFProtection.get_csrf_token()
    session = Map.put(session, "_csrf_token", Plug.CSRFProtection.dump_state())

    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:secret_key_base, secret_key_base)
      |> Plug.Session.call(Plug.Session.init(Endpoint.session_options()))
      |> fetch_session()

    conn =
      session
      |> Enum.reduce(conn, fn {key, value}, conn -> put_session(conn, key, value) end)
      |> send_resp(200, "")

    {conn.resp_cookies[@cookie].value, csrf}
  end

  defp refused_login(:no_cookie, _clock) do
    {_cookie, csrf} = cookie(%{})
    {nil, csrf}
  end

  defp refused_login(:empty_cookie, _clock), do: {"", "csrf"}
  defp refused_login(:garbage, _clock), do: {"not-a-session", "csrf"}

  defp refused_login(:changed, _clock) do
    {cookie, csrf} = login()
    middle = div(byte_size(cookie), 2)
    <<head::binary-size(^middle), char, rest::binary>> = cookie
    {<<head::binary, if(char == ?A, do: ?B, else: ?A), rest::binary>>, csrf}
  end

  defp refused_login(:other_key, _clock),
    do: cookie(session_for(create_session!()), String.duplicate("other-key", 8))

  defp refused_login(:no_token, _clock), do: cookie(%{})
  defp refused_login(:not_binary, _clock), do: cookie(session_with_token(12_345))

  defp refused_login(:unknown, _clock) do
    unknown = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    cookie(session_with_token(unknown))
  end

  defp refused_login(:deleted, _clock) do
    token = create_session!()
    :ok = Sessions.delete(token)
    cookie(session_for(token))
  end

  defp refused_login(:idle, clock) do
    login = login()
    set_time(clock, t0() + @idle)
    login
  end

  # The user is active all the time, so only the absolute timeout ends the session.
  defp refused_login(:absolute, clock) do
    token = create_session!()
    step = div(@idle, 2)

    for time <- step..(@absolute - 1)//step do
      set_time(clock, t0() + time)
      :ok = Sessions.touch(token)
    end

    set_time(clock, t0() + @absolute)
    cookie(session_for(token))
  end

  # A session map as after a login, but with an other value for the token.
  defp session_with_token(value) do
    token = create_session!()
    Map.put(session_for(token), token_key(token), value)
  end

  # --- HTTP/1.1 ----------------------------------------------------------------

  defp tcp_connect!(port) do
    {:ok, socket} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], @timeout)

    socket
  end

  # Opens a connection, sends one request and keeps the connection open.
  defp open_served!(port) do
    socket = tcp_connect!(port)
    :ok = :gen_tcp.send(socket, "GET /robots.txt HTTP/1.1\r\nhost: localhost\r\n\r\n")

    case :gen_tcp.recv(socket, 0, 900) do
      {:ok, "HTTP/1.1 200" <> _} -> socket
      other -> flunk("a connection got no answer: #{inspect(other)}")
    end
  end

  defp get!(port, path, cookie) do
    socket = tcp_connect!(port)

    :ok =
      :gen_tcp.send(socket, [
        "GET #{path} HTTP/1.1\r\nhost: localhost\r\naccept: text/html\r\n",
        cookie_header(cookie),
        "connection: close\r\n\r\n"
      ])

    {head, body} = socket |> recv_all("") |> split_head!()
    %{status: status(head), head: head, body: body}
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, @timeout) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  # Sends the upgrade request of a WebSocket. Gives the status and the open socket.
  defp upgrade(port, cookie, csrf, options \\ []) do
    socket = tcp_connect!(port)
    csrf_param = if csrf, do: %{"_csrf_token" => csrf}, else: %{}

    query =
      %{"vsn" => "2.0.0"}
      |> Map.merge(csrf_param)
      |> Map.merge(Keyword.get(options, :params, %{}))
      |> URI.encode_query()

    origin = Keyword.get(options, :origin, @origin)

    :ok =
      :gen_tcp.send(socket, [
        "GET /live/websocket?#{query} HTTP/1.1\r\nhost: localhost\r\n",
        "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-version: 13\r\n",
        "sec-websocket-key: #{Base.encode64(:crypto.strong_rand_bytes(16))}\r\n",
        if(origin, do: "origin: #{origin}\r\n", else: ""),
        cookie_header(cookie),
        Keyword.get(options, :headers, []),
        "\r\n"
      ])

    {head, buffer} = recv_head!(socket, "")
    %{status: status(head), socket: socket, buffer: buffer}
  end

  defp connect!(port, {cookie, csrf}) do
    ws = upgrade(port, cookie, csrf)
    assert ws.status == 101
    ws
  end

  defp cookie_header(nil), do: ""
  defp cookie_header(cookie), do: "cookie: #{@cookie}=#{cookie}\r\n"

  defp recv_head!(socket, acc) do
    if acc =~ "\r\n\r\n" do
      split_head!(acc)
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, @timeout)
      recv_head!(socket, acc <> data)
    end
  end

  defp split_head!(response) do
    assert [head, rest] = String.split(response, "\r\n\r\n", parts: 2)
    {head, rest}
  end

  defp status("HTTP/1.1 " <> <<status::binary-size(3), _rest::binary>>),
    do: String.to_integer(status)

  # --- WebSocket (RFC 6455) ----------------------------------------------------

  defp send!(ws, data), do: :ok = :gen_tcp.send(ws.socket, data)

  # A client frame. `fin` is 0 or 1, `opcode` is 0 for a continuation.
  defp frame(fin, opcode, payload) do
    size = byte_size(payload)
    mask = :crypto.strong_rand_bytes(4)
    pad = mask |> :binary.copy(div(size, 4) + 1) |> binary_part(0, size)

    length =
      cond do
        size <= 125 -> <<1::1, size::7>>
        size <= 65_535 -> <<1::1, 126::7, size::16>>
      end

    <<fin::1, 0::3, opcode::4, length::binary, mask::binary, :crypto.exor(payload, pad)::binary>>
  end

  # Sends the message in two frames. Each frame is within the frame limit.
  defp send_fragments!(ws, message) do
    <<first::binary-size(@max_fragment), rest::binary>> = message
    send!(ws, [frame(0, 1, first), frame(1, 0, rest)])
  end

  # A heartbeat message of exactly `size` bytes.
  defp heartbeat(ref, size) do
    encode = &Jason.encode!([nil, ref, "phoenix", "heartbeat", %{"pad" => &1}])
    message = encode.(String.duplicate("a", size - byte_size(encode.(""))))
    assert byte_size(message) == size
    message
  end

  # Joins the LiveView of the page `html`, as the LiveView client does.
  defp join!(ws, html, csrf) do
    [main] =
      html |> LazyHTML.from_document() |> LazyHTML.query("[data-phx-main]") |> Enum.to_list()

    [id] = LazyHTML.attribute(main, "id")
    [session] = LazyHTML.attribute(main, "data-phx-session")
    [static] = LazyHTML.attribute(main, "data-phx-static")

    payload = %{
      "url" => "http://localhost/",
      "params" => %{"_csrf_token" => csrf, "_mounts" => 0},
      "session" => session,
      "static" => static
    }

    send!(ws, frame(1, 1, Jason.encode!(["1", "1", "lv:" <> id, "phx_join", payload])))
    {["1", "1", _topic, "phx_reply", reply], ws} = recv_json!(ws)
    {reply, ws}
  end

  defp recv_json!(ws) do
    assert {:ok, {1, text}, ws} = recv_frame(ws)
    {Jason.decode!(text), ws}
  end

  # The next server frame. The server does not mask its frames.
  defp recv_frame(ws) do
    case decode(ws.buffer) do
      {opcode, payload, rest} ->
        {:ok, {opcode, payload}, %{ws | buffer: rest}}

      :more ->
        with {:ok, data} <- :gen_tcp.recv(ws.socket, 0, @timeout),
             do: recv_frame(%{ws | buffer: ws.buffer <> data})
    end
  end

  defp decode(<<_::4, opcode::4, 0::1, 127::7, n::64, data::binary-size(n), rest::binary>>),
    do: {opcode, data, rest}

  defp decode(<<_::4, opcode::4, 0::1, 126::7, n::16, data::binary-size(n), rest::binary>>),
    do: {opcode, data, rest}

  defp decode(<<_::4, opcode::4, 0::1, n::7, data::binary-size(n), rest::binary>>) when n < 126,
    do: {opcode, data, rest}

  defp decode(_buffer), do: :more

  defp assert_closed(ws) do
    case recv_frame(ws) do
      {:ok, {8, _payload}, _ws} -> :ok
      {:error, reason} when reason in [:closed, :econnreset] -> :ok
      other -> flunk("the socket is open: #{inspect(other, printable_limit: 120)}")
    end
  end

  # Close code 1009 (message too big), or the TCP connection ends before the client can read
  # the close frame.
  defp assert_closed_for_size(ws) do
    case recv_frame(ws) do
      {:ok, {8, <<code::16, _reason::binary>>}, _ws} -> assert code == 1009
      {:error, reason} when reason in [:closed, :econnreset] -> :ok
      other -> flunk("the socket is open: #{inspect(other, printable_limit: 120)}")
    end
  end
end
