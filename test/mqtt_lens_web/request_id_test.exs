defmodule MqttLensWeb.RequestIdTest do
  @moduledoc """
  The request ID of the public endpoint has only safe characters (ml-y05.35.1.5).

  Specs: features/web-security.md ("Errors": the log has the same request ID as the
  response), architecture/observability.md (JSON logs with request IDs).

  ## Contract

    * A value of the request header `x-request-id` is safe when it has 20 to 200 characters
      and each character is one of A-Z, a-z, 0-9, `-` and `_`. The app uses a safe value with
      no change, so that a reverse proxy can connect its log with the log of the app.
    * The app does not use any other value and does not repair it: it makes a new ID. No part
      of the value comes into the response, the log metadata or a log line.
    * More than one header: the ID is one of the safe values of the client or a new ID. The
      tests do not tell which one.
    * The ID is in the response header `x-request-id` (one time) and in the Logger metadata
      `:request_id`. A request that `Plug.Parsers` refuses has it only in the metadata,
      because Phoenix makes this error page from the conn before the plugs. A response header
      with the same ID is permitted there.

  All tests go through `MqttLensWeb.Endpoint`, thus they check the position of the plug too.
  The log lines are made with the formatter options of config/config.exs.

  Not async: the tests set the Logger level to `:info` (the prod level) and add a `:logger`
  handler.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLensWeb.Endpoint

  @moduletag :capture_log

  @header "x-request-id"
  @safe ~r/\A[A-Za-z0-9_-]{20,200}\z/
  @safe_bytes Enum.concat([?A..?Z, ?a..?z, ?0..?9, [?-, ?_]])

  # Each value that the app must not use has one of these words at each end. So a value that
  # the app cuts or repairs is found too.
  @head "zqheadzq"
  @tail "zqtailzq"

  # The ID of an earlier request in the same process.
  @old_id "old-id-of-an-earlier-request"

  @good "good-id_of_the-proxy-01"
  @good2 "good-id_of_the-proxy-02"

  @safe_values [
    {"20 characters", String.duplicate("a", 20)},
    {"200 characters", String.duplicate("Z", 200)},
    {"all 64 safe characters", List.to_string(@safe_bytes)},
    {"only digits", "01234567890123456789"},
    {"only '-'", String.duplicate("-", 20)},
    {"only '_'", String.duplicate("_", 20)},
    {"a UUID", "3f0c1c9e-6d0b-4d53-9c55-0a4f1d2b7e61"}
  ]

  @bad_values [
    {"the text of a log event",
     ~s(#{@head} login_success sub="admin" email="a@example.com" #{@tail})},
    {"a space", "#{@head}0123456789 #{@tail}"},
    {"'='", "#{@head}0123456789=#{@tail}"},
    {"a double quote", ~s(#{@head}0123456789"#{@tail})},
    {"a single quote", "#{@head}0123456789'#{@tail}"},
    {"a dot", "#{@head}0123456789.#{@tail}"},
    {"a colon", "#{@head}0123456789:#{@tail}"},
    {"a bracket", "#{@head}0123456789[error]#{@tail}"},
    {"two IDs with a comma", "#{@head}-0123456789-0123456789,0123456789-0123456789-#{@tail}"},
    {"a line break between two safe lines",
     "#{@head}-0123456789-0123456789\n0123456789-0123456789-#{@tail}"},
    {"a line break at the end", "#{@head}0123456789#{@tail}\n"},
    {"a line break at the start", "\n#{@head}0123456789#{@tail}"},
    {"CR and LF", "#{@head}0123456789\r\n#{@tail}"},
    {"a NUL byte", "#{@head}0123456789\0#{@tail}"},
    {"an escape sequence", "#{@head}0123456789\e[31m#{@tail}"},
    {"a letter that is not ASCII", "#{@head}0123456789é#{@tail}"},
    {"a digit that is not ASCII", "#{@head}0123456789٣#{@tail}"},
    {"the Kelvin sign", "#{@head}0123456789\u212A#{@tail}"},
    {"a byte that is not UTF-8", @head <> "0123456789" <> <<0xFF>> <> @tail},
    {"19 characters", "#{@head}123#{@tail}"},
    {"201 characters", @head <> String.duplicate("a", 185) <> @tail},
    {"5 000 characters", @head <> String.duplicate("a", 4_984) <> @tail},
    {"8 characters", @head}
  ]

  setup do
    old_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: old_level) end)

    id = :mqtt_lens_request_id_test_probe
    _ = :logger.remove_handler(id)
    :ok = :logger.add_handler(id, __MODULE__.LogProbe, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  describe "a safe value (criterion 1)" do
    for {name, value} <- @safe_values do
      @value value

      test "#{name}: the app uses it with no change" do
        assert @value =~ @safe
        result = request([@value])

        assert id!(result) == @value
        assert_logged(result, @value)
      end
    end
  end

  describe "each other value (criterion 2)" do
    for {name, value} <- @bad_values do
      @value value

      test "#{name}: the app makes a new ID" do
        assert_not_used(request([@value]))
      end
    end

    test "an empty value: the app makes a new ID" do
      assert_not_used(request([""]))
    end

    test "each byte that is not safe, at the start, in the middle and at the end" do
      used =
        for byte <- 0..255,
            byte not in @safe_bytes,
            {place, value} <- [
              start: <<byte>> <> @head <> "0123456789" <> @tail,
              middle: @head <> "01234" <> <<byte>> <> "56789" <> @tail,
              end: @head <> "0123456789" <> @tail <> <<byte>>
            ],
            result = request([value]),
            not new_id?(result),
            do: {byte, place}

      assert used == []
    end

    test "two requests get different new IDs" do
      [first, second] = for _ <- 1..2, do: id!(request(["#{@head} #{@tail} 0123456789"]))
      assert first != second
    end
  end

  describe "more than one header (criterion 3)" do
    @bad ~s(#{@head} login_success sub="admin" #{@tail})
    @short @head

    for {name, values} <- [
          {"bad, good", [@bad, @good]},
          {"good, bad", [@good, @bad]},
          {"bad, bad", [@bad, @bad]},
          {"good, bad, good", [@good, @bad, @good2]},
          {"bad, good, bad", [@bad, @good, @bad]},
          {"short, bad", [@short, @bad]},
          {"empty, bad", ["", @bad]},
          {"empty, good", ["", @good]},
          {"good, good", [@good, @good2]}
        ] do
      @values values

      test "#{name}: a bad value is not used" do
        result = request(@values)
        id = id!(result)

        assert id =~ @safe
        assert id != @old_id
        refute_client_text(result)
        assert_logged(result, id)
      end
    end
  end

  describe "no header (criterion 4)" do
    test "the app makes a new ID" do
      assert_not_used(request([]))
    end

    test "two requests get different IDs" do
      assert id!(request([])) != id!(request([]))
    end
  end

  # {name, status, is the ID in the response header now?}
  @refused [
    {:not_found, 404, true},
    {:redirect_to_login, 302, true},
    {:wrong_accept, 406, true},
    {:no_csrf_token, 403, true},
    {:rate_limit, 429, true},
    {:bad_query, 400, false},
    {:body_too_large, 413, false},
    {:multipart, 415, false}
  ]

  describe "a request that a later plug refuses (criterion 5)" do
    for {name, status, in_response?} <- @refused do
      @name name
      @status status
      @in_response in_response?

      test "#{name} (#{status}): a safe value is used" do
        result = refused(@name, [@good])

        assert result.status == @status
        assert result.metadata[:request_id] == @good
        assert_response_id(result, @good, @in_response)
        assert_logged(result, @good)
      end

      test "#{name} (#{status}): a bad value is not used" do
        result = refused(@name, [~s(#{@head} login_success sub="admin" #{@tail})])
        id = result.metadata[:request_id]

        assert result.status == @status
        assert id =~ @safe
        assert id != @old_id
        assert_response_id(result, id, @in_response)
        refute_client_text(result)
        assert_logged(result, id)
      end
    end
  end

  # The parser of Bandit gives the header, and one process has more than one request.
  describe "a real connection" do
    setup do
      options = [plug: Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
      server = start_supervised!({Bandit, options})
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :line])

      on_exit(fn -> :gen_tcp.close(socket) end)
      %{socket: socket}
    end

    test "a bad value after a safe value gets a new ID", %{socket: socket} do
      assert [@good] = http_ids(socket, ["X-Request-ID: #{@good}"])
      assert Enum.any?(log_lines(events()), &String.contains?(&1, "request_id=#{@good} "))

      assert [id] = http_ids(socket, [~s(X-Request-ID: #{@head} login_success sub="a" #{@tail})])
      assert id =~ @safe
      assert id != @good

      events = events()
      assert Enum.any?(log_lines(events), &String.contains?(&1, "request_id=#{id} "))
      refute client_text?(log_lines(events))
      refute client_text?(Enum.map(events, &text(&1.meta)))
    end

    test "a bad value in the second header line is not used", %{socket: socket} do
      lines = ["X-Request-ID: #{@head}.0123456789.#{@tail}", "x-request-id: #{@good}"]

      for lines <- [lines, Enum.reverse(lines)] do
        assert [id] = http_ids(socket, lines)
        assert id =~ @safe
        refute client_text?([id | log_lines(events())])
      end
    end
  end

  # -- checks -----------------------------------------------------------------

  # The one ID of the request: the same in the response and in the log metadata.
  defp id!(result) do
    assert length(result.ids) == 1, "expected one #{@header} header, got #{inspect(result.ids)}"
    id = hd(result.ids)
    assert result.metadata[:request_id] == id
    id
  end

  defp assert_not_used(result) do
    id = id!(result)

    assert new_id?(result), "the ID is not a new safe ID: #{inspect(id)}"
    refute_client_text(result)
    assert_logged(result, id)
  end

  defp new_id?(%{ids: [id]} = result) do
    id =~ @safe and id != @old_id and result.metadata[:request_id] == id and
      not client_text?([id])
  end

  defp new_id?(_result), do: false

  defp refute_client_text(result) do
    refute client_text?([text(result.headers), result.body]), "text of the client in the response"
    refute client_text?([text(result.metadata)]), "text of the client in the log metadata"

    refute client_text?(Enum.map(result.events, &text(&1.meta))),
           "text of the client in the metadata of a log event"

    lines = log_lines(result.events)
    refute client_text?(lines), "text of the client in a log line: #{inspect(lines)}"
  end

  defp client_text?(texts), do: Enum.any?(texts, &String.contains?(&1, [@head, @tail]))

  # The request made log lines, and each one that has a request ID has this one.
  defp assert_logged(result, id) do
    lines = log_lines(result.events)
    assert Enum.any?(lines, &String.contains?(&1, "request_id=#{id} "))

    for event <- result.events, Map.has_key?(event.meta, :request_id) do
      assert event.meta.request_id == id
    end
  end

  defp assert_response_id(result, id, true), do: assert(result.ids == [id])
  defp assert_response_id(result, id, false), do: assert(result.ids in [[], [id]])

  # -- requests ---------------------------------------------------------------

  defp request(values, method \\ :get, path \\ "/login", body \\ nil, change \\ & &1) do
    # Only the log events and the response of this request.
    clear_mailbox()
    Logger.reset_metadata(request_id: @old_id)

    conn = build_conn() |> put_req_header("accept", "text/html") |> change.()
    # No check of the value here: put_req_header/3 can refuse a value in a test.
    headers = for value <- values, do: {@header, value}
    conn = %{conn | req_headers: headers ++ conn.req_headers}

    {status, headers, body} = sent(fn -> dispatch(conn, @endpoint, method, path, body) end)

    %{
      status: status,
      headers: headers,
      body: body,
      ids: for({@header, value} <- headers, do: value),
      metadata: Logger.metadata(),
      events: Enum.filter(events(), &(&1.meta[:pid] == self()))
    }
  end

  # For some errors Phoenix sends the error page and then raises again.
  defp sent(fun) do
    conn = fun.()
    {conn.status, conn.resp_headers, conn.resp_body}
  rescue
    exception ->
      receive do
        {ref, {status, headers, body}} when is_reference(ref) -> {status, headers, body}
      after
        0 -> flunk("no response sent before: " <> Exception.message(exception))
      end
  end

  defp refused(:not_found, values), do: request(values, :get, "/no-such-page")
  defp refused(:redirect_to_login, values), do: request(values, :get, "/")
  defp refused(:bad_query, values), do: request(values, :get, "/login?a=%FF")

  defp refused(:wrong_accept, values),
    do: request(values, :get, "/login", nil, &put_req_header(&1, "accept", "image/png"))

  defp refused(:no_csrf_token, values) do
    # Plug.Test turns the CSRF check off for a test conn.
    enforce = &put_private(&1, :plug_skip_csrf_protection, false)
    request(values, :delete, "/auth/logout", nil, enforce)
  end

  defp refused(:rate_limit, values) do
    peer = build_conn().remote_ip
    from = &put_peer(&1, peer)
    for _ <- 1..5, do: assert(request([], :get, "/auth/logged-out", nil, from).status == 200)
    request(values, :get, "/auth/logged-out", nil, from)
  end

  defp refused(:body_too_large, values) do
    type = &put_req_header(&1, "content-type", "application/x-www-form-urlencoded")
    request(values, :post, "/", "a=" <> String.duplicate("x", 16 * 1024), type)
  end

  defp refused(:multipart, values) do
    type = &put_req_header(&1, "content-type", "multipart/form-data; boundary=b")
    body = ~s(--b\r\nContent-Disposition: form-data; name="a"\r\n\r\n1\r\n--b--\r\n)
    request(values, :post, "/", body, type)
  end

  # Sends GET /login on the open connection. Gives the request IDs of the response.
  defp http_ids(socket, lines) do
    request = ["GET /login HTTP/1.1", "Host: localhost", "Accept: text/html" | lines]
    :ok = :gen_tcp.send(socket, Enum.map(request, &[&1, "\r\n"]) ++ ["\r\n"])

    assert "HTTP/1.1 200" <> _ = recv_line!(socket)
    headers = recv_headers(socket, [])
    {"content-length", length} = List.keyfind(headers, "content-length", 0)

    :ok = :inet.setopts(socket, packet: :raw)
    {:ok, _body} = :gen_tcp.recv(socket, String.to_integer(length), 5_000)
    :ok = :inet.setopts(socket, packet: :line)

    for {@header, value} <- headers, do: value
  end

  defp recv_headers(socket, headers) do
    case recv_line!(socket) do
      "\r\n" ->
        headers

      line ->
        [name, value] = String.split(line, ":", parts: 2)
        recv_headers(socket, [{String.downcase(name), String.trim(value)} | headers])
    end
  end

  defp recv_line!(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
    line
  end

  # -- log --------------------------------------------------------------------

  # A handler runs in the process that logs. Phoenix logs before it sends the response, so all
  # events are in the mailbox when the response is here.
  defp events(acc \\ []) do
    receive do
      {:log_probe, event} -> events([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp clear_mailbox do
    receive do
      _message -> clear_mailbox()
    after
      0 -> :ok
    end
  end

  defp log_lines(events) do
    {module, config} =
      :logger |> Application.fetch_env!(:default_formatter) |> Logger.Formatter.new()

    for event <- events, do: event |> module.format(config) |> IO.chardata_to_string()
  end

  defp text(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  defmodule LogProbe do
    @moduledoc false
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_probe, event})
  end
end
