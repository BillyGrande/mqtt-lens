defmodule MqttLens.Auth.CallExitCase do
  @moduledoc """
  Shared helpers of the tests in this file (ml-afc.5.7).

  Contract under test. A call of `MqttLens.Auth.Flows` or `MqttLens.Auth.Sessions` that fails
  stays an exit of the caller. The exit reason is one atom of a closed list:

    * `:auth_flows_timeout`, `:auth_sessions_timeout`: no reply in the time limit.
    * `:auth_flows_noproc`, `:auth_sessions_noproc`: the process is not there.
    * `:auth_flows_down`, `:auth_sessions_down`: the process stops during the call. The stop
      reason is not in the exit reason.

  It is an atom and not a tuple, because `MqttLens.LogFilter` keeps only an atom reason in the
  crash line of a request. Thus the log names the module and the class of the failure.
  """
  use ExUnit.CaseTemplate

  alias MqttLens.Auth.Flows
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Scope

  @filter_id :mqtt_lens_log_filter
  @token "test-token-7Yq2-do-not-show-9Kx4-0123456789"
  @claims %{
    sub: "claim-sub-do-not-show",
    email: "claim-email-do-not-show@example.org",
    name: "claim-name-do-not-show",
    roles: ["claim-role-do-not-show"],
    scope: %Scope{roles: ["scope-role-do-not-show"]},
    id_token: "eyJ.id-token-do-not-show.sig"
  }

  using do
    quote do
      import ExUnit.CaptureLog
      import MqttLens.Auth.CallExitCase

      alias MqttLens.Auth.Flows
      alias MqttLens.Auth.Sessions
    end
  end

  defmodule Web do
    @moduledoc false
    alias MqttLens.Auth.CallExitCase

    # One request runs one client function. The path is the name of the operation.
    def init(opts), do: opts

    def call(conn, _opts) do
      [name] = conn.path_info
      :logger.update_process_metadata(%{call_exit_op: name})
      CallExitCase.run(name)
      Plug.Conn.send_resp(conn, 200, "no exit")
    end
  end

  # All client functions that call one of the two processes.
  def ops, do: ~w(flows_put flows_take sessions_create sessions_lookup sessions_touch
                  sessions_delete)

  def run("flows_put"), do: Flows.put(%{})
  def run("flows_take"), do: Flows.take(@token)
  def run("sessions_create"), do: Sessions.create(@claims)
  def run("sessions_lookup"), do: Sessions.lookup(@token)
  def run("sessions_touch"), do: Sessions.touch(@token)
  def run("sessions_delete"), do: Sessions.delete(@token)

  def server("flows_" <> _), do: Flows
  def server("sessions_" <> _), do: Sessions

  def expected("flows_" <> _, :timeout), do: :auth_flows_timeout
  def expected("flows_" <> _, :noproc), do: :auth_flows_noproc
  def expected("flows_" <> _, :down), do: :auth_flows_down
  def expected("sessions_" <> _, :timeout), do: :auth_sessions_timeout
  def expected("sessions_" <> _, :noproc), do: :auth_sessions_noproc
  def expected("sessions_" <> _, :down), do: :auth_sessions_down

  # --- processes ------------------------------------------------------------

  # Stops the children of the application. They come back at the end.
  def stop_app_children do
    Enum.each([Flows, Sessions], &stop_app_child/1)
  end

  defp stop_app_child(mod) do
    case Supervisor.terminate_child(MqttLens.Supervisor, mod) do
      :ok ->
        ExUnit.Callbacks.on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, mod) end)

      {:error, :not_found} ->
        :ok
    end
  end

  # `:temporary`: a stop in a test is not followed by a restart.
  def start_server(mod, opts \\ []) do
    ExUnit.Callbacks.start_supervised!(Supervisor.child_spec({mod, opts}, restart: :temporary))
  end

  # --- callers --------------------------------------------------------------

  # Runs one client function in a new process. The process keeps its mailbox until
  # `mailbox/1`, so a late message stays visible.
  def start_caller(name) do
    test = self()

    pid =
      spawn_link(fn ->
        send(test, {:caller_result, self(), result(fn -> run(name) end)})

        receive do
          {:mailbox, ^test} -> :ok
        end

        {:messages, messages} = Process.info(self(), :messages)
        send(test, {:caller_mailbox, self(), messages})
      end)

    {name, pid}
  end

  defp result(fun) do
    {:returned, fun.()}
  catch
    kind, reason -> {kind, reason}
  end

  def await_result({_name, pid}) do
    receive do
      {:caller_result, ^pid, result} -> result
    after
      10_000 -> raise "the caller has no result"
    end
  end

  def mailbox({_name, pid}) do
    send(pid, {:mailbox, self()})

    receive do
      {:caller_mailbox, ^pid, messages} -> messages
    after
      2_000 -> raise "the caller gave no mailbox"
    end
  end

  # --- requests -------------------------------------------------------------

  def trace(server), do: :erlang.trace(Process.whereis(server), true, [:receive])

  # Waits until `count` calls are in the mailbox of the traced processes. Returns the calls.
  def await_requests(count) do
    for _ <- 1..count//1 do
      receive do
        {:trace, _pid, :receive, {:"$gen_call", _from, request}} -> request
      after
        4_000 -> raise "a call did not reach the process"
      end
    end
  end

  # --- HTTP and log ---------------------------------------------------------

  def start_http do
    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: Web, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  def send_request(port, name) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "GET /#{name} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
      )

    {name, socket}
  end

  def status({_name, socket}) do
    {:ok, "HTTP/1.1 " <> <<status::binary-size(3)>> <> _} = :gen_tcp.recv(socket, 0, 10_000)
    :gen_tcp.close(socket)
    String.to_integer(status)
  end

  # The client functions must be safe with no filter. Thus the tests remove
  # `MqttLens.LogFilter` and get the log events as the request process makes them.
  def collect_raw_log do
    handler = :mqtt_lens_call_exit_test
    level = Logger.level()
    :ok = :logger.remove_primary_filter(@filter_id)
    Logger.configure(level: :debug)
    :ok = :logger.add_handler(handler, __MODULE__, %{config: %{test_pid: self()}})

    ExUnit.Callbacks.on_exit(fn ->
      :logger.remove_handler(handler)
      Logger.configure(level: level)
      MqttLens.LogFilter.install()
    end)

    :ok
  end

  # The callback of a logger handler.
  def log(%{meta: %{call_exit_op: _}} = event, %{config: %{test_pid: pid}}),
    do: send(pid, {:log_event, event})

  def log(_event, _config), do: :ok

  # The crash line of the request of each operation.
  def await_events(names) do
    Map.new(names, fn name ->
      receive do
        {:log_event, %{meta: %{call_exit_op: ^name}} = event} -> {name, event}
      after
        2_000 -> raise "no log event of the request #{name}"
      end
    end)
  end

  def event_text(%{msg: {:string, text}, meta: meta}),
    do: IO.chardata_to_string(text) <> "\n" <> dump(meta[:crash_reason])

  def filtered_line(event) do
    %{msg: {:string, text}} = MqttLens.LogFilter.filter(event, [])
    IO.chardata_to_string(text)
  end

  # --- values that must not be visible ----------------------------------------

  def dump(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  # The names of the values of the call that are in `text`: the raw, hex, Base64 and
  # inspect/1 forms. The value is not in the result, so a failure does not show it.
  def leaks(text, requests) do
    claims = Map.delete(@claims, :scope)

    known =
      for value <- [@token, "scope-role-do-not-show" | binaries(claims)], do: {:known, value}

    # The token hash, the state, the nonce, the PKCE verifier and the claims.
    sent = for value <- binaries(requests), byte_size(value) >= 8, do: {:sent, value}

    hash = {:token_hash, :crypto.hash(:sha256, @token)}

    [hash | known ++ sent]
    |> Enum.filter(fn {_, value} -> Enum.any?(forms(value), &String.contains?(text, &1)) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
  end

  defp forms(value) do
    [
      value,
      inspect(value, limit: :infinity),
      Base.encode16(value, case: :lower),
      Base.encode16(value, case: :upper),
      Base.encode64(value, padding: false),
      Base.url_encode64(value, padding: false)
    ]
  end

  defp binaries(value) when is_binary(value), do: [value]
  defp binaries(value) when is_tuple(value), do: value |> Tuple.to_list() |> binaries()
  defp binaries([head | tail]), do: binaries(head) ++ binaries(tail)
  defp binaries(%_{} = value), do: value |> Map.from_struct() |> binaries()
  defp binaries(value) when is_map(value), do: value |> Map.to_list() |> binaries()
  defp binaries(_value), do: []
end

defmodule MqttLens.Auth.CallExitTimeoutTest do
  @moduledoc """
  The time limit of a call to `Auth.Flows` and `Auth.Sessions` (ml-afc.5.7, criteria 1 to 4).

  The limit is 5 s and the public functions have no option for it. Thus `setup_all` suspends
  the two processes, starts all calls at the same time and waits one time. The tests then
  examine the results.
  """
  use MqttLens.Auth.CallExitCase, async: false

  alias MqttLens.Auth.CallExitCase

  setup_all do
    stop_app_children()
    collect_raw_log()
    start_server(Flows)
    start_server(Sessions)
    port = start_http()

    for mod <- [Flows, Sessions] do
      trace(mod)
      :ok = :sys.suspend(mod)
    end

    {data, _log} =
      with_log(fn ->
        callers = Enum.map(ops(), &start_caller/1)
        sockets = Enum.map(ops(), &send_request(port, &1))
        requests = await_requests(2 * length(ops()))

        results = Map.new(callers, &{elem(&1, 0), await_result(&1)})
        statuses = Map.new(sockets, &{elem(&1, 0), status(&1)})
        events = await_events(ops())

        # The processes now handle the old calls, thus each late reply is sent.
        for mod <- [Flows, Sessions] do
          :ok = :sys.resume(mod)
          _ = :sys.get_state(mod)
        end

        mailboxes = Map.new(callers, &{elem(&1, 0), mailbox(&1)})

        %{
          requests: requests,
          results: results,
          statuses: statuses,
          events: events,
          mailboxes: mailboxes
        }
      end)

    data
  end

  for name <- CallExitCase.ops() do
    @op name

    test "#{name}: the caller exits with the fixed reason (criteria 1, 2 and 3)", ctx do
      assert {:exit, reason} = ctx.results[@op]
      assert leaks(dump(reason), ctx.requests) == [], "the exit reason has a value of the call"
      assert reason == expected(@op, :timeout)
    end

    test "#{name}: the log with no filter has no value of the call (criteria 1 and 4)", ctx do
      assert leaks(event_text(ctx.events[@op]), ctx.requests) == [],
             "the crash line of the request has a value of the call"
    end

    test "#{name}: the filtered crash line names the module and the class (criterion 2)", ctx do
      assert filtered_line(ctx.events[@op]) =~ Atom.to_string(expected(@op, :timeout))
    end
  end

  test "each request gets the status 500 (criterion 3)", ctx do
    assert ctx.statuses == Map.new(ops(), &{&1, 500})
  end

  test "no late reply is in the mailbox of the caller (criterion 4)", ctx do
    for name <- ops() do
      assert ctx.mailboxes[name] == [], "#{name}: a message stays in the mailbox"
    end
  end
end

defmodule MqttLens.Auth.CallExitTest do
  @moduledoc """
  A call to `Auth.Flows` or `Auth.Sessions` when the process is not there or stops during the
  call (ml-afc.5.7, criteria 1 to 3). See `MqttLens.Auth.CallExitCase` for the contract.
  """
  use MqttLens.Auth.CallExitCase, async: false

  alias MqttLens.Auth.CallExitCase

  @moduletag :capture_log

  # A value in the stop reason of the process. It is not in the list of the known values.
  @stop_value "stop-reason-value-do-not-show"

  setup do
    stop_app_children()
  end

  # Starts the process, suspends it, waits for the call, then stops the process.
  # Returns the result of the caller, its mailbox and the calls.
  defp stop_during_call(name, stop) do
    mod = server(name)
    pid = start_server(mod)
    trace(mod)
    :ok = :sys.suspend(pid)

    caller = start_caller(name)
    requests = await_requests(1)
    stop.(pid)

    result = await_result(caller)
    mailbox = mailbox(caller)
    stop_supervised(mod)
    {result, mailbox, requests}
  end

  defp assert_fixed_exit({result, mailbox, requests}, reasons) do
    assert {:exit, reason} = result
    text = dump(reason)
    assert leaks(text, requests) == [], "the exit reason has a value of the call"
    refute text =~ @stop_value, "the exit reason has the stop reason of the process"
    assert reason in reasons, "not a fixed reason of the closed list: #{dump(reason)}"
    assert mailbox == [], "a message stays in the mailbox of the caller"
  end

  for name <- CallExitCase.ops() do
    @op name

    describe "#{name}" do
      test "the process is not there (criteria 1, 2 and 3)" do
        caller = start_caller(@op)
        result = await_result(caller)
        assert_fixed_exit({result, mailbox(caller), []}, [expected(@op, :noproc)])
      end

      test "the process stops with a reason that is not in the closed list (criteria 1 and 2)" do
        reasons = [
          {:odd, @stop_value},
          :an_atom_that_is_not_in_the_list,
          {%RuntimeError{message: @stop_value}, [{__MODULE__, :f, [@stop_value], []}]},
          {:shutdown, @stop_value},
          # The outer reason has the name of an other class, but the process did stop.
          {:timeout, @stop_value},
          {:noproc, {GenServer, :call, [Flows, {:put, @stop_value}, 5_000]}}
        ]

        for stop_reason <- reasons do
          outcome = stop_during_call(@op, &Process.exit(&1, stop_reason))
          assert_fixed_exit(outcome, [expected(@op, :down)])
        end
      end

      test "the process stops as usual or is killed (criteria 1 and 2)" do
        stops = [
          &Process.exit(&1, :kill),
          &:sys.terminate(&1, :normal),
          &:sys.terminate(&1, :shutdown)
        ]

        for stop <- stops do
          assert_fixed_exit(stop_during_call(@op, stop), [expected(@op, :down)])
        end
      end

      test "a stop reason :timeout or :noproc gives a reason of the closed list" do
        # GenServer.call/3 gives the same exit as for its own time limit. Thus each class is
        # correct.
        closed = for class <- [:timeout, :noproc, :down], do: expected(@op, class)

        for stop_reason <- [:timeout, :noproc] do
          outcome = stop_during_call(@op, &Process.exit(&1, stop_reason))
          assert_fixed_exit(outcome, closed)
        end
      end
    end
  end

  describe "crash line of a request" do
    setup do
      collect_raw_log()
      %{port: start_http()}
    end

    test "the process is not there (criteria 1, 2 and 3)", %{port: port} do
      for name <- ops() do
        assert port |> send_request(name) |> status() == 500
        event = await_events([name])[name]

        assert leaks(event_text(event), []) == [], "#{name}: a value of the call is in the log"
        # The values of put/1 are not known here, but the call with its keys must not be there.
        refute event_text(event) =~ "pkce_verifier", "#{name}: the call is in the log"
        assert filtered_line(event) =~ Atom.to_string(expected(name, :noproc))
      end
    end

    test "the process stops during the call (criteria 1, 2 and 3)", %{port: port} do
      for name <- ops() do
        mod = server(name)
        pid = start_server(mod)
        trace(mod)
        :ok = :sys.suspend(pid)

        request = send_request(port, name)
        calls = await_requests(1)
        Process.exit(pid, {:odd, @stop_value})
        assert status(request) == 500
        event = await_events([name])[name]

        assert leaks(event_text(event), calls) == [],
               "#{name}: a value of the call is in the log"

        refute event_text(event) =~ @stop_value, "#{name}: the stop reason is in the log"
        assert filtered_line(event) =~ Atom.to_string(expected(name, :down))
        stop_supervised(mod)
      end
    end
  end
end

defmodule MqttLens.Auth.CallExitHttpTest do
  @moduledoc """
  The HTTP answer when `Auth.Flows` or `Auth.Sessions` is not there (ml-afc.5.7, criterion 3):
  login, callback, logout and a page with a session give the 500 page, no redirect and no
  cookie, as before the change. The exit reaches the endpoint with the fixed reason.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Flows
  alias MqttLens.Auth.Oidc
  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :capture_log
  @moduletag :tmp_dir

  @flow_cookie "__Host-mlens-flow"
  @endpoint_url [scheme: "https", host: "mqtt-lens.example.org", port: 443]
  @group "/mqtt-lens/dev"

  setup ctx do
    for key <- [:oidc, :roles] do
      old = Application.fetch_env(:mqtt_lens, key)

      on_exit(fn ->
        case old do
          {:ok, value} -> Application.put_env(:mqtt_lens, key, value)
          :error -> Application.delete_env(:mqtt_lens, key)
        end
      end)
    end

    fp = FakeProvider.start!()
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, fp.client_secret <> "\n")

    table = %{
      "issuer" => fp.issuer,
      "insecure_http_issuer" => true,
      "client_id" => fp.client_id,
      "client_secret_file" => secret_file,
      "scopes" => ["openid", "groups"]
    }

    {:ok, role} =
      Role.new(%{"name" => "viewer", "groups" => [@group], "allow" => ["plant/#"], "deny" => []})

    Application.put_env(:mqtt_lens, :oidc, OidcConfig.load!(%{"oidc" => table}, @endpoint_url))
    Application.put_env(:mqtt_lens, :roles, [role])

    start_test_sessions()
    start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
    wait_ready(500)
    %{fp: fp}
  end

  defp wait_ready(0), do: flunk("the provider worker is not ready")

  defp wait_ready(count) do
    unless Oidc.ready?() do
      Process.sleep(10)
      wait_ready(count - 1)
    end
  end

  defp stop_flows do
    :ok = Supervisor.terminate_child(MqttLens.Supervisor, Flows)
    on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, Flows) end)
  end

  # The request ends with the 500 page and the exit with the reason `reason`.
  defp assert_500(reason, request) do
    test = self()

    {status, headers, body} =
      assert_error_sent(500, fn ->
        try do
          request.()
        catch
          kind, value ->
            send(test, {:raised, unwrap(kind, value)})
            :erlang.raise(kind, value, __STACKTRACE__)
        end
      end)

    assert status == 500
    assert body == "Internal Server Error"
    names = Enum.map(headers, &elem(&1, 0))
    refute "location" in names
    refute "set-cookie" in names

    assert_received {:raised, {kind, value}}
    assert kind == :exit
    # The message shows no value of the call.
    assert value == reason or flunk("the exit reason is not #{inspect(reason)}")
  end

  defp unwrap(_kind, %Plug.Conn.WrapperError{kind: kind, reason: reason}), do: {kind, reason}
  defp unwrap(kind, reason), do: {kind, reason}

  test "login with no Flows process" do
    stop_flows()
    assert_500(:auth_flows_noproc, fn -> get(build_conn(), "/auth/login") end)
  end

  test "callback with no Flows process" do
    {:ok, id, flow} = Flows.put(%{})
    stop_flows()

    assert_500(:auth_flows_noproc, fn ->
      build_conn()
      |> put_req_cookie(@flow_cookie, id)
      |> get("/auth/callback", %{"code" => "some-code", "state" => flow.state})
    end)
  end

  test "callback with no Sessions process", %{fp: fp} do
    login = get(build_conn(), "/auth/login")
    [location] = get_resp_header(login, "location")
    params = URI.decode_query(URI.parse(location).query)
    code = FakeProvider.authorize(fp, params)
    :ok = stop_supervised(Sessions)

    assert_500(:auth_sessions_noproc, fn ->
      build_conn()
      |> put_req_cookie(@flow_cookie, login.resp_cookies[@flow_cookie].value)
      |> get("/auth/callback", %{"code" => code, "state" => params["state"]})
    end)
  end

  test "logout with no Sessions process" do
    conn = logged_in_conn(create_session!())
    :ok = stop_supervised(Sessions)
    assert_500(:auth_sessions_noproc, fn -> delete(conn, "/auth/logout") end)
  end

  test "a page with a session and no Sessions process" do
    conn = logged_in_conn(create_session!())
    :ok = stop_supervised(Sessions)
    assert_500(:auth_sessions_noproc, fn -> get(conn, "/") end)
  end
end
