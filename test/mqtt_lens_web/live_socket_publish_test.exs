defmodule MqttLensWeb.LiveSocketPublishTest do
  @moduledoc """
  The send events over a real WebSocket connection (ml-orl.8, criterion 1: P4.15; SECURITY).

  Spec: features/publish.md, P4.3 and P4.15; features/web-security.md ("Cross-site protection
  (T9)"). `MqttLensWeb.LiveSocketConnectTest` has the general tests of the upgrade.

  A client with a wrong origin, no session or no CSRF token gets HTTP 403 for the upgrade. The
  tests then still write the frames of a send on the connection, as an attacker can do. The page
  gets no event: no call of `MqttLens.Publish`, no audit line and no call of the MQTT client.
  The control test does the same steps with a correct upgrade, and the message goes out.

  The client is :gen_tcp (HTTP/1.1 and RFC 6455).

  Not async: the tests use registered processes and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLens.PublisherSetup, only: [publish_calls: 0, topic: 0]
  import MqttLensWeb.PublishPage, only: [calls: 1, new_session: 0, start_page_world: 0, trace: 0]

  alias MqttLens.PublishSetup
  alias MqttLensWeb.Endpoint

  @moduletag :capture_log

  @cookie "__Host-mlens"
  @origin "http://localhost"
  @timeout 5_000
  # A form sends a space as "+", and a line feed as three bytes.
  @payload " a+b\r\n%41&c=é\t "

  setup do
    world = start_page_world()
    options = [plug: Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    server = start_supervised!(Supervisor.child_spec({Bandit, options}, id: :http_server))
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    {_page, token} = new_session()
    {cookie, csrf} = cookie(session_for(token))
    html = get!(port, cookie)
    assert html =~ "Signed in as"

    %{world: world, port: port, cookie: cookie, csrf: csrf, html: html}
  end

  test "control: with a correct origin, session and CSRF token the message goes out", context do
    {101, socket} = upgrade(context, [])
    topic = join(socket, context)
    push(socket, topic, "form", "prepare_publish", form())
    id = await_draft_id(socket, "")
    push(socket, topic, "click", "confirm_publish", %{"draft" => id, "value" => ""})

    lines = PublishSetup.await_lines(context.world, 2)
    assert Enum.map(lines, & &1["result"]) == [nil, "sent"]
    assert [%{topic: "lab/test/a/set", payload: @payload}] = publish_calls()
  end

  for {name, options} <- [
        {"a wrong origin", [origin: "https://other.example"]},
        {"an origin that starts with the correct one",
         [origin: "http://localhost.other.example:80"]},
        {"no session cookie", [cookie: nil]},
        {"the cookie of a page with no login", [cookie: :no_login]},
        {"no CSRF token", [csrf: nil]},
        {"a wrong CSRF token", [csrf: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]}
      ] do
    @options options
    test "SECURITY: with #{name} no event gets to the page", context do
      calls = trace()
      {status, socket} = upgrade(context, @options)
      assert status == 403

      # The server can close the connection before it reads these frames.
      _ = join_frame(socket, context)
      topic = lv_topic(context)
      _ = send_event(socket, topic, "form", "prepare_publish", form())
      confirm = %{"draft" => String.duplicate("0", 32)}
      _ = send_event(socket, topic, "click", "confirm_publish", confirm)
      Process.sleep(200)

      assert calls(calls) == []
      assert PublishSetup.lines(context.world) == []
      assert publish_calls() == []
    end
  end

  # P4.7: no HTTP request sends a message, also not with a valid session and CSRF token.
  test "SECURITY: no HTTP request with the values of the events makes a call", context do
    calls = trace()
    body = form() <> "&draft=" <> String.duplicate("0", 32) <> "&_csrf_token=" <> context.csrf

    for method <- ["GET", "POST", "PUT"], path <- ["/", "/publish", "/live/websocket"] do
      socket = connect!(context.port)

      :ok =
        :gen_tcp.send(socket, [
          "#{method} #{path}?#{body} HTTP/1.1\r\nhost: localhost\r\norigin: #{@origin}\r\n",
          "cookie: #{@cookie}=#{context.cookie}\r\nconnection: close\r\n",
          "content-type: application/x-www-form-urlencoded\r\n",
          "content-length: #{byte_size(body)}\r\n\r\n",
          body
        ])

      assert "HTTP/1.1 " <> _ = recv_all(socket, "")
    end

    assert calls(calls) == []
    assert publish_calls() == []
  end

  # --- the events of the LiveView client ------------------------------------------------------

  defp form, do: URI.encode_query(%{"topic" => topic(), "payload" => @payload})

  defp main(%{html: html}) do
    [main] =
      html |> LazyHTML.from_document() |> LazyHTML.query("[data-phx-main]") |> Enum.to_list()

    main
  end

  defp lv_topic(context) do
    [id] = LazyHTML.attribute(main(context), "id")
    "lv:" <> id
  end

  defp join(socket, context) do
    :ok = join_frame(socket, context)
    {text, _rest} = recv_frame!(socket, "")
    assert [_, _, topic, "phx_reply", %{"status" => "ok"}] = Jason.decode!(text)
    topic
  end

  defp join_frame(socket, context) do
    main = main(context)
    [session] = LazyHTML.attribute(main, "data-phx-session")
    [static] = LazyHTML.attribute(main, "data-phx-static")

    payload = %{
      "url" => "http://localhost/",
      "params" => %{"_csrf_token" => context.csrf, "_mounts" => 0},
      "session" => session,
      "static" => static
    }

    send_frame(socket, ["1", "1", lv_topic(context), "phx_join", payload])
  end

  defp push(socket, topic, type, event, value),
    do: :ok = send_event(socket, topic, type, event, value)

  defp send_event(socket, topic, type, event, value) do
    payload = %{"type" => type, "event" => event, "value" => value}
    send_frame(socket, ["1", "2", topic, "event", payload])
  end

  # The only value of 32 hexadecimal digits in the changes of the page.
  defp await_draft_id(socket, buffer) do
    {text, rest} = recv_frame!(socket, buffer)

    case Regex.run(~r/(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])/, text) do
      [id] -> id
      nil -> await_draft_id(socket, rest)
    end
  end

  # --- cookie and HTTP --------------------------------------------------------------------------

  # The cookie that the endpoint writes for `session`, and its CSRF token.
  defp cookie(session) do
    secret = Endpoint.config(:secret_key_base)
    Plug.CSRFProtection.load_state(secret, nil)
    Plug.CSRFProtection.delete_csrf_token()
    csrf = Plug.CSRFProtection.get_csrf_token()
    session = Map.put(session, "_csrf_token", Plug.CSRFProtection.dump_state())

    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:secret_key_base, secret)
      |> Plug.Session.call(Plug.Session.init(Endpoint.session_options()))
      |> fetch_session()

    conn =
      session
      |> Enum.reduce(conn, fn {key, value}, conn -> put_session(conn, key, value) end)
      |> send_resp(200, "")

    {conn.resp_cookies[@cookie].value, csrf}
  end

  defp connect!(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], @timeout)
    socket
  end

  defp get!(port, cookie) do
    socket = connect!(port)

    :ok =
      :gen_tcp.send(socket, [
        "GET / HTTP/1.1\r\nhost: localhost\r\naccept: text/html\r\n",
        "cookie: #{@cookie}=#{cookie}\r\nconnection: close\r\n\r\n"
      ])

    assert ["HTTP/1.1 200" <> _, body] =
             socket |> recv_all("") |> String.split("\r\n\r\n", parts: 2)

    body
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, @timeout) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, _reason} -> acc
    end
  end

  # The options replace a correct value. `nil` removes it.
  defp upgrade(context, options) do
    cookie =
      case Keyword.get(options, :cookie, context.cookie) do
        :no_login -> elem(cookie(%{}), 0)
        cookie -> cookie
      end

    csrf = Keyword.get(options, :csrf, context.csrf)
    query = %{"vsn" => "2.0.0"} |> Map.merge(if(csrf, do: %{"_csrf_token" => csrf}, else: %{}))
    socket = connect!(context.port)

    :ok =
      :gen_tcp.send(socket, [
        "GET /live/websocket?#{URI.encode_query(query)} HTTP/1.1\r\nhost: localhost\r\n",
        "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-version: 13\r\n",
        "sec-websocket-key: #{Base.encode64(:crypto.strong_rand_bytes(16))}\r\n",
        "origin: #{Keyword.get(options, :origin, @origin)}\r\n",
        if(cookie, do: "cookie: #{@cookie}=#{cookie}\r\n", else: ""),
        "\r\n"
      ])

    {status(recv_head(socket, "")), socket}
  end

  # The server sends no frame before the join, so the head has no bytes after it.
  defp recv_head(socket, acc) do
    if acc =~ "\r\n\r\n" do
      acc
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, @timeout)
      recv_head(socket, acc <> data)
    end
  end

  defp status("HTTP/1.1 " <> <<status::binary-size(3), _rest::binary>>),
    do: String.to_integer(status)

  # --- WebSocket (RFC 6455) -----------------------------------------------------------------------

  # One masked text frame.
  defp send_frame(socket, message) do
    payload = Jason.encode!(message)
    size = byte_size(payload)
    mask = :crypto.strong_rand_bytes(4)
    pad = mask |> :binary.copy(div(size, 4) + 1) |> binary_part(0, size)
    length = if size <= 125, do: <<1::1, size::7>>, else: <<1::1, 126::7, size::16>>
    :gen_tcp.send(socket, [<<0x81>>, length, mask, :crypto.exor(payload, pad)])
  end

  defp recv_frame!(socket, buffer) do
    case decode(buffer) do
      {payload, rest} ->
        {payload, rest}

      :more ->
        assert {:ok, data} = :gen_tcp.recv(socket, 0, @timeout)
        recv_frame!(socket, buffer <> data)
    end
  end

  defp decode(<<0x81, 127, n::64, data::binary-size(n), rest::binary>>), do: {data, rest}
  defp decode(<<0x81, 126, n::16, data::binary-size(n), rest::binary>>), do: {data, rest}
  defp decode(<<0x81, n, data::binary-size(n), rest::binary>>) when n < 126, do: {data, rest}
  defp decode(_buffer), do: :more
end
