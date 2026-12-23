defmodule MqttLens.LogFilterRestTest do
  @moduledoc """
  Tests of `MqttLens.LogFilter` for the crash events of a Task, a plain process and an HTTP
  request (ml-e68, T17).

  Contract, when a binary construction fails (`<>` or `<<>>` with a bad segment):

    * The log and the event that a handler gets have no value: not as text, not as a number
      list, not as hex.
    * The log names the exception type, the module, the function and the line.
    * The `crash_reason` metadata stays `{reason, stacktrace}` and has no value.
    * The event is not dropped.

  The same is true for each other exception with a value in its text or in its stack, for
  example KeyError, FunctionClauseError and MatchError (criterion 6). Only what is on an
  allow-list goes into the log. The tests also use an exception module that only this file has,
  so a list of known exceptions with a value is not sufficient.

  The events come from their real source: `Task`, the emulator and Bandit. The application is
  active, so its primary filter runs before the translator of Elixir. The test handler gets
  each event after all primary filters, and the test formats it as the console does.

  Spec: architecture/observability.md ("Crash reports and library log events (T17)").
  """
  use ExUnit.Case, async: false

  # The console shows the log of a test only when the test fails.
  @moduletag :capture_log

  @file_name "log_filter_rest_test.exs"

  # Text and bytes that are not UTF-8. Only test data.
  @payload "Zq7#VxW!kJ9" <> <<207, 151, 202, 203, 228, 246>>
  @number 918_273_645_546_372_819

  # --- code that crashes --------------------------------------------------------------------

  defmodule Builder do
    @moduledoc false

    def build(:concat, value), do: "x" <> value
    def build(:binary, value), do: <<value::binary>>
    def build(:size, value), do: <<value::binary-size(64)>>
    def build(:integer, value), do: <<value::integer>>
    def build(:float, value), do: <<value::float>>
    def build(:utf8, value), do: <<value::utf8>>

    # The process ends with an exception struct, not with the reason of the VM.
    def rebuild(kind, value) do
      build(kind, value)
    rescue
      error -> reraise error, __STACKTRACE__
    end
  end

  defmodule OddError do
    @moduledoc false
    defexception [:value]

    @impl true
    def message(%{value: value}), do: "odd value: #{inspect(value)}"
  end

  defmodule Failure do
    @moduledoc false
    # Each function call stays in a tuple, so the frame of `fail/2` stays in the stack.

    def fail(:key_of_map, value), do: {:done, map(:name, value).missing}
    def fail(:key_fetch, value), do: {:done, Map.fetch!(map(:name, value), :missing)}
    def fail(:key_is_value, value), do: {:done, Map.fetch!(map(:name, 1), value)}
    def fail(:function_clause, value), do: {:done, only_zero(value)}
    def fail(:case_clause, value), do: {:done, case(value, do: (0 -> :zero))}
    def fail(:runtime, value), do: raise("text: #{inspect(value)}")
    def fail(:odd, value), do: raise(OddError, value: value)
    def fail(:erlang, value), do: :erlang.error({:odd_reason, value})
    def fail(:throw, value), do: throw({:odd_throw, value})

    def fail(:match, value) do
      {:ok, result} = value
      {:done, result}
    end

    # The process ends with an exception struct, not with the reason of the VM.
    def refail(kind, value) do
      fail(kind, value)
    rescue
      error -> reraise error, __STACKTRACE__
    end

    defp only_zero(0), do: :zero
    defp map(key, value), do: Map.new([{key, value}])
  end

  defmodule Job do
    @moduledoc false
    # The kind and the value for the HTTP tests. They are not in the request, so they are not
    # in the conn or in the options of the plug.
    use Agent

    def start_link(_arg), do: Agent.start_link(fn -> nil end, name: __MODULE__)
    def put(job), do: Agent.update(__MODULE__, fn _old -> job end)

    def run do
      case Agent.get(__MODULE__, & &1) do
        {:fail, kind, value} -> Failure.fail(kind, value)
        {kind, value} -> byte_size(Builder.build(kind, value))
      end
    end
  end

  defmodule Server do
    @moduledoc false
    use GenServer

    @impl true
    def init(arg), do: {:ok, arg}

    @impl true
    def handle_call({:build, kind, value}, _from, state) do
      {:reply, Builder.build(kind, value), state}
    end

    def call_new({kind, value}) do
      {:ok, pid} = GenServer.start(__MODULE__, nil)
      GenServer.call(pid, {:build, kind, value})
    end
  end

  defmodule CrashLive do
    @moduledoc false
    use Phoenix.LiveView

    @impl true
    def mount(_params, _session, socket), do: {:ok, assign(socket, size: Job.run())}

    @impl true
    def render(assigns), do: ~H"<p>{@size}</p>"
  end

  defmodule Router do
    @moduledoc false
    use Plug.Router

    plug :match
    plug :dispatch

    get "/router" do
      send_resp(conn, 200, "#{Job.run()}")
    end
  end

  defmodule Web do
    @moduledoc false
    @behaviour Plug

    alias Phoenix.LiveView.Controller

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, test_pid) do
      send(test_pid, {:request_pid, self()})
      page(conn, conn.request_path)
    end

    defp page(conn, "/plug"), do: Plug.Conn.send_resp(conn, 200, "#{Job.run()}")
    defp page(conn, "/router"), do: Router.call(conn, Router.init([]))

    defp page(conn, "/live") do
      conn
      |> Plug.Conn.put_private(:phoenix_endpoint, MqttLensWeb.Endpoint)
      |> Controller.live_render(CrashLive)
    end

    defp page(conn, "/server") do
      Plug.Conn.send_resp(conn, 200, Server.call_new(Agent.get(Job, & &1)))
    end
  end

  # --- cases --------------------------------------------------------------------------------

  # Each kind of a failed construction, with its value.
  defp cases do
    [
      concat: [@payload, <<228>>],
      binary: @number,
      size: @payload,
      integer: @payload,
      float: @payload,
      utf8: @payload
    ]
  end

  # {name, function that starts the crash}. The function returns the pid that crashes.
  defp crashes(:task) do
    start = fn fun -> elem(Task.start(fun), 1) end

    for {kind, value} <- cases(),
        {name, run} <- [
          fun: fn -> start.(fn -> Builder.build(kind, value) end) end,
          exception: fn -> start.(fn -> Builder.rebuild(kind, value) end) end,
          args: fn -> elem(Task.start(Builder, :build, [kind, value]), 1) end,
          supervised: fn -> supervised_task(kind, value) end
        ],
        do: {{name, kind}, line(kind, value), run}
  end

  defp crashes(:spawn) do
    for {kind, value} <- cases(),
        {name, run} <- [
          fun: fn -> spawn(fn -> Builder.build(kind, value) end) end,
          exception: fn -> spawn(fn -> Builder.rebuild(kind, value) end) end,
          args: fn -> spawn(Builder, :build, [kind, value]) end
        ],
        do: {{name, kind}, line(kind, value), run}
  end

  defp crashes(:http) do
    port = start_http()

    for path <- ["/plug", "/router", "/live"], {kind, value} <- cases() do
      {{path, kind}, line(kind, value), fn -> request(port, path, {kind, value}) end}
    end
  end

  # The other failures (criterion 6), with the exception type that the log must name. A
  # throw and an error reason of Erlang code have no exception type.
  defp failures do
    [
      key_of_map: "KeyError",
      key_fetch: "KeyError",
      key_is_value: "KeyError",
      function_clause: "FunctionClauseError",
      match: "MatchError",
      case_clause: "CaseClauseError",
      runtime: "RuntimeError",
      odd: "OddError",
      erlang: "",
      throw: ""
    ]
  end

  # {name, exception type, place, function that starts the crash}.
  defp other_crashes(path) do
    start = failure_starter(path)

    for {kind, type} <- failures(), {name, run} <- start.(kind, @payload) do
      {{name, kind}, type, elem(unfiltered_failure(kind, @payload), 1), run}
    end
  end

  defp failure_starter(:task) do
    fn kind, value ->
      [
        fun: fn -> elem(Task.start(fn -> Failure.fail(kind, value) end), 1) end,
        exception: fn -> elem(Task.start(fn -> Failure.refail(kind, value) end), 1) end,
        args: fn -> elem(Task.start(Failure, :fail, [kind, value]), 1) end
      ]
    end
  end

  defp failure_starter(:spawn) do
    fn kind, value ->
      [
        fun: fn -> spawn(fn -> Failure.fail(kind, value) end) end,
        exception: fn -> spawn(fn -> Failure.refail(kind, value) end) end,
        args: fn -> spawn(Failure, :fail, [kind, value]) end
      ]
    end
  end

  defp failure_starter(:http) do
    port = start_http()

    fn kind, value ->
      for path <- ["/plug", "/router", "/live"] do
        {path, fn -> request(port, path, {:fail, kind, value}) end}
      end
    end
  end

  # The text of the failure with no filter, and its place: the first frame of `Failure`.
  defp unfiltered_failure(kind, value) do
    Failure.fail(kind, value)
    flunk("fail(#{inspect(kind)}, _) does not fail")
  catch
    class, reason ->
      {Failure, function, args, location} = List.keyfind(__STACKTRACE__, Failure, 0)
      arity = if is_list(args), do: length(args), else: args
      line = Keyword.fetch!(location, :line)
      {Exception.format(class, reason, __STACKTRACE__), {function, arity, line}}
  end

  defp supervised_task(kind, value) do
    {:ok, sup} = Task.Supervisor.start_link()
    Task.Supervisor.async_nolink(sup, Builder, :build, [kind, value]).pid
  end

  # The line of the failed construction.
  defp line(kind, value), do: elem(unfiltered(kind, value), 1)

  defp unfiltered(kind, value) do
    Builder.build(kind, value)
    flunk("build(#{inspect(kind)}, _) does not fail")
  rescue
    error in ArgumentError ->
      [{Builder, :build, 2, location} | _] = __STACKTRACE__
      {Exception.message(error), Keyword.fetch!(location, :line)}
  end

  # --- HTTP ---------------------------------------------------------------------------------

  # Bandit with the log options of the public endpoint (config/config.exs).
  defp start_http do
    start_supervised!(Job)
    http = Application.fetch_env!(:mqtt_lens, MqttLensWeb.Endpoint)[:http]

    server =
      start_supervised!(
        {Bandit,
         plug: {Web, self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         http_options: Keyword.get(http, :http_options, [])}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  # Sends one request and returns the pid of the process that ran the plug.
  defp request(port, path, job) do
    Job.put(job)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "GET #{path} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
      )

    assert {:ok, "HTTP/1.1 500 " <> _} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    assert_receive {:request_pid, pid}, 1_000
    pid
  end

  # --- log ----------------------------------------------------------------------------------

  @doc false
  # A logger handler: it sends each event, as a handler gets it, to the test process.
  def log(event, %{config: %{test_pid: pid}}), do: send(pid, {:log_event, event})

  # Runs `run` and returns the log of its process in the console format, and its events.
  # The event of a plain process comes from the emulator, also after the process is down.
  defp crash(run) do
    handler = :mqtt_lens_log_filter_rest_test
    :ok = :logger.add_handler(handler, __MODULE__, %{config: %{test_pid: self()}})

    events =
      try do
        pid = run.()
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000

        receive do
          {:log_event, %{meta: %{pid: ^pid}} = event} -> [event | events(pid)]
        after
          2_000 -> flunk("no log event of the process")
        end
      after
        :logger.remove_handler(handler)
      end

    {Enum.map_join(events, &console/1), events}
  end

  defp events(pid) do
    receive do
      {:log_event, %{meta: %{pid: ^pid}} = event} -> [event | events(pid)]
    after
      0 -> []
    end
  end

  # The text of the event as the default handler writes it.
  defp console(event) do
    {formatter, config} = Logger.default_formatter()
    IO.chardata_to_string(formatter.format(event, config))
  end

  defp crash_reasons(events),
    do: for(%{meta: %{crash_reason: reason}} <- events, do: reason)

  # The parts of the payload (and the number) that are in the text, in any form.
  defp leaks(text) do
    compact = String.replace(text, ~r/[\s_]/, "")
    bytes = :binary.bin_to_list(@payload)

    plain = for chunk <- windows(bytes, 4), do: {text, :binary.list_to_bin(chunk)}
    numbers = for chunk <- windows(bytes, 3), do: {compact, Enum.join(chunk, ",")}

    hex =
      for chunk <- windows(bytes, 4), case <- [:upper, :lower] do
        {compact, chunk |> :binary.list_to_bin() |> Base.encode16(case: case)}
      end

    number = {compact, Integer.to_string(@number)}

    for {where, part} <- [number | plain ++ numbers ++ hex],
        :binary.match(where, part) != :nomatch,
        uniq: true,
        do: part
  end

  defp windows(bytes, size), do: Enum.chunk_every(bytes, size, 1, :discard)

  # A term as text, with no limits: binaries as text and as numbers.
  defp dump(term) do
    opts = [limit: :infinity, printable_limit: :infinity, structs: false]

    inspect(term, opts) <>
      "\n" <> inspect(term, [binaries: :as_binaries, charlists: :as_lists] ++ opts)
  end

  # --- one assertion for each criterion -----------------------------------------------------

  defp assert_no_value(path) do
    for {name, _line, run} <- crashes(path) do
      {log, events} = crash(run)
      assert leaks(log) == [], "#{inspect(name)}: the log has a part of the value:\n#{log}"
      messages = Enum.map(events, & &1.msg)
      assert leaks(dump(messages)) == [], "#{inspect(name)}: the message has a part of the value"
    end
  end

  defp assert_type_and_place(path) do
    for {name, line, run} <- crashes(path) do
      {log, _events} = crash(run)
      assert log =~ "[error]", "#{inspect(name)}: no error log:\n#{log}"
      assert log =~ "ArgumentError", "#{inspect(name)}: no exception type:\n#{log}"
      assert log =~ "#{@file_name}:#{line}", "#{inspect(name)}: no line:\n#{log}"
      assert log =~ "#{inspect(Builder)}.build/2", "#{inspect(name)}: no function:\n#{log}"
    end
  end

  defp assert_clean_metadata(path) do
    for {name, _line, run} <- crashes(path) do
      {_log, events} = crash(run)
      reasons = crash_reasons(events)
      assert reasons != [], "#{inspect(name)}: no crash_reason"
      assert leaks(dump(reasons)) == [], "#{inspect(name)}: crash_reason has a part of the value"

      # The metadata still has the type and the stack of the crash.
      for reason <- reasons do
        assert {_type, [_ | _] = stack} = reason
        assert Enum.any?(stack, &match?({Builder, :build, 2, _location}, &1)), inspect(name)
      end

      assert leaks(dump(Enum.map(events, & &1.meta))) == [],
             "#{inspect(name)}: the metadata has a part of the value"
    end
  end

  # --- the same for the other exceptions (criterion 6) --------------------------------------

  defp assert_other_no_value(path) do
    for {name, _type, _place, run} <- other_crashes(path) do
      {log, events} = crash(run)
      assert leaks(log) == [], "#{inspect(name)}: the log has a part of the value:\n#{log}"
      messages = Enum.map(events, & &1.msg)
      assert leaks(dump(messages)) == [], "#{inspect(name)}: the message has a part of the value"
    end
  end

  defp assert_other_type_and_place(path) do
    for {name, type, {function, arity, line}, run} <- other_crashes(path) do
      {log, _events} = crash(run)
      assert log =~ "[error]", "#{inspect(name)}: no error log:\n#{log}"
      assert log =~ type, "#{inspect(name)}: no exception type #{type}:\n#{log}"
      assert log =~ "#{@file_name}:#{line}", "#{inspect(name)}: no line:\n#{log}"

      assert log =~ "#{inspect(Failure)}.#{function}/#{arity}",
             "#{inspect(name)}: no function with its arity:\n#{log}"
    end
  end

  defp assert_other_clean_metadata(path) do
    for {name, _type, {function, arity, _line}, run} <- other_crashes(path) do
      {_log, events} = crash(run)
      reasons = crash_reasons(events)
      assert reasons != [], "#{inspect(name)}: no crash_reason"

      assert leaks(dump(Enum.map(events, & &1.meta))) == [],
             "#{inspect(name)}: the metadata (crash_reason) has a part of the value"

      for reason <- reasons do
        assert {_type, [_ | _] = stack} = reason
        assert Enum.any?(stack, &match?({Failure, ^function, ^arity, _}, &1)), inspect(name)
      end
    end
  end

  # --- control ------------------------------------------------------------------------------

  test "control: leaks/1 finds the value in the exception text of each case" do
    for {kind, value} <- cases() do
      {message, _line} = unfiltered(kind, value)
      assert leaks(message) != [], "leaks/1 finds nothing for #{kind}: #{message}"
    end
  end

  test "control: leaks/1 finds the value in the text of each other failure" do
    for {kind, type} <- failures() do
      {text, _place} = unfiltered_failure(kind, @payload)
      assert leaks(text) != [], "leaks/1 finds nothing for #{kind}: #{text}"
      assert text =~ type
    end
  end

  # --- criteria 1, 2 and 3 ------------------------------------------------------------------

  for {path, title} <- [task: "Task", spawn: "plain process", http: "HTTP request"] do
    describe "#{title}: failed binary construction" do
      @path path

      test "the log has no value (criterion 1)", do: assert_no_value(@path)

      test "the log names the type, module, function and line (criterion 2)",
        do: assert_type_and_place(@path)

      test "the crash_reason metadata has no value (criterion 3)",
        do: assert_clean_metadata(@path)
    end
  end

  # --- criterion 6 --------------------------------------------------------------------------

  for {path, title} <- [task: "Task", spawn: "plain process", http: "HTTP request"] do
    describe "#{title}: other exceptions (criterion 6)" do
      @path path

      test "the log has no value", do: assert_other_no_value(@path)

      test "the log names the type, module, function and line",
        do: assert_other_type_and_place(@path)

      test "the crash_reason metadata has no value", do: assert_other_clean_metadata(@path)
    end
  end

  describe "a process that calls a server that crashes" do
    # The exit reason of the caller has the reason of the server and the call message.
    test "a Task logs its crash with no value (criteria 1 and 3)" do
      {log, events} =
        crash(fn ->
          elem(Task.start(fn -> Server.call_new({:concat, cases()[:concat]}) end), 1)
        end)

      assert log =~ "[error]"
      assert leaks(log) == [], "the log has a part of the value:\n#{log}"
      assert leaks(dump(events)) == [], "the event has a part of the value"
    end

    test "an HTTP request logs its crash with no value (criteria 1 and 3)" do
      port = start_http()
      {log, events} = crash(fn -> request(port, "/server", {:concat, cases()[:concat]}) end)

      assert log =~ "[error]"
      assert leaks(log) == [], "the log has a part of the value:\n#{log}"
      assert leaks(dump(events)) == [], "the event has a part of the value"
    end
  end

  describe "plain process on a node with a name" do
    # The emulator then uses a different format text, with the name of the node.
    test "the log has no value and names the type and the place (criteria 1, 2 and 3)" do
      for {kind, value} <- cases() do
        {log, events} =
          crash(fn ->
            pid = spawn(fn -> :ok end)

            stack = [
              {Builder, :build, 2,
               [
                 file: ~c"test/mqtt_lens/#{@file_name}",
                 line: line(kind, value),
                 error_info: %{
                   cause: {1, :binary, :type, value},
                   function: :format_bs_fail,
                   module: :erl_erts_errors
                 }
               ]}
            ]

            :logger.error(
              ~c"Error in process ~p on node ~p with exit value:~n~p~n",
              [pid, :some_node@localhost, {:badarg, stack}],
              %{pid: pid, error_logger: %{emulator: true, tag: :error}}
            )

            pid
          end)

        assert leaks(log) == [], "the log has a part of the value:\n#{log}"
        assert leaks(dump(events)) == [], "the event has a part of the value"
        assert log =~ "ArgumentError"
        assert log =~ "#{@file_name}:#{line(kind, value)}"
        assert log =~ "#{inspect(Builder)}.build/2"
      end
    end
  end

  describe "log events with no crash" do
    test "they are not changed" do
      {_id, {fun, arg}} =
        Enum.find(:logger.get_primary_config().filters, fn {_id, {fun, _arg}} ->
          Function.info(fun, :module) == {:module, MqttLens.LogFilter}
        end)

      meta = %{pid: self(), time: :logger.timestamp(), gl: Process.group_leader()}

      events = [
        %{level: :error, msg: {:string, "port in use"}, meta: Map.put(meta, :domain, [:bandit])},
        %{level: :error, msg: {~c"Errors: ~p", [3]}, meta: meta},
        %{level: :info, msg: {:report, %{label: :other, report: %{count: 3}}}, meta: meta}
      ]

      for event <- events, do: assert(fun.(event, arg) in [event, :ignore])
    end
  end
end
