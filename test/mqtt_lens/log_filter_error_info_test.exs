defmodule MqttLens.LogFilterErrorInfoTest do
  @moduledoc """
  Tests of `MqttLens.LogFilter` for the location of a stack frame (ml-rs6, T17).

  When a binary construction fails (`<>` or `<<>>` with a bad segment), the VM puts the bad
  value in the location of the first stack frame: `error_info: %{cause: {_, _, _, value}}`. The
  Elixir translator makes the exception text from it. Thus a payload can go into the log, also
  when the exit reason is only `:badarg`.

  Contract:

    * The location of a frame keeps only `:file`, `:line` and the `:module` of `:error_info`.
    * The report still names the exception type, the module, the function and the line.
    * A frame or a location of an unknown shape does not make the filter raise. The filter
      returns a report (it does not drop the crash), and the report has no unknown value.

  `leaks/1` finds a part of the payload as text, as a number list (also in `<<...>>`) and as
  hex. A search for the plain text alone does not find a number list. The control test shows
  that `leaks/1` finds the value in the error text when no filter is used.

  Out of scope: log events that are not OTP crash reports.

  Spec: architecture/observability.md ("Crash reports and library log events (T17)").
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  # Text and bytes that are not UTF-8. Only test data. The crash report of a LiveView has its
  # random ID (A-Z a-z 0-9 _ -). Thus the payload has no 3 of these characters in sequence:
  # `leaks/1` must not find a part of the payload in a random ID (ml-d2h).
  @payload "Zq*7V|xW?kJ^9" <> <<207, 1, 2, 3, 228, 246>>
  @number 918_273_645_546_372_819

  # --- processes that crash -----------------------------------------------------------------

  defmodule Builder do
    @moduledoc false

    def build(:concat, value), do: "x" <> value
    def build(:binary, value), do: <<value::binary>>
    def build(:size, value), do: <<value::binary-size(64)>>
    def build(:integer, value), do: <<value::integer>>
    def build(:float, value), do: <<value::float>>
    def build(:utf8, value), do: <<value::utf8>>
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

    # This process crashes because the process that it calls crashes.
    def handle_call({:forward, pid, request}, _from, state) do
      {:reply, GenServer.call(pid, request), state}
    end
  end

  defmodule Statem do
    @moduledoc false
    @behaviour :gen_statem

    @impl true
    def callback_mode, do: :handle_event_function

    @impl true
    def init(arg), do: {:ok, :ready, arg}

    @impl true
    def handle_event({:call, from}, {:build, kind, value}, _state, _data) do
      {:keep_state_and_data, [{:reply, from, Builder.build(kind, value)}]}
    end
  end

  defmodule CrashLive do
    @moduledoc false
    use Phoenix.LiveView

    @impl true
    def mount(_params, _session, socket), do: {:ok, assign(socket, value: nil, size: 0)}

    @impl true
    def render(assigns), do: ~H"<p>{@size}</p>"

    @impl true
    def handle_info({:put, value}, socket), do: {:noreply, assign(socket, value: value)}

    def handle_info({:build, kind, value}, socket) do
      {:noreply, assign(socket, size: byte_size(Builder.build(kind, value)))}
    end

    @impl true
    def handle_event("build", _params, socket) do
      {:noreply, assign(socket, size: byte_size(Builder.build(:concat, socket.assigns.value)))}
    end
  end

  # --- helpers ------------------------------------------------------------------------------

  # Each kind of a failed construction puts its value in the cause. The value of :concat has
  # the shape of ml-sma: a list of two binaries.
  defp cases do
    [
      concat: [<<228>>, @payload],
      binary: @number,
      size: @payload,
      integer: @payload,
      float: @payload,
      utf8: @payload
    ]
  end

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

  defp refute_leak(text) do
    assert leaks(text) == [], "the output has a part of the payload:\n#{text}"
  end

  # A term as text, with no limits: binaries as text and as numbers.
  defp dump(term) do
    opts = [limit: :infinity, printable_limit: :infinity, structs: false]

    inspect(term, opts) <>
      "\n" <> inspect(term, [binaries: :as_binaries, charlists: :as_lists] ++ opts)
  end

  # The error text and the line of the failed construction, with no filter.
  defp unfiltered(kind, value) do
    Builder.build(kind, value)
    flunk("build(#{inspect(kind)}, _) does not fail")
  rescue
    error in ArgumentError ->
      [{Builder, :build, 2, location} | _] = __STACKTRACE__
      {Exception.message(error), Keyword.fetch!(location, :line)}
  end

  @doc false
  # A logger handler: it sends each event, as a handler gets it, to the test process.
  def log(event, %{config: %{test_pid: pid}}), do: send(pid, {:log_event, event})

  # Runs `fun`, waits until each of `pids` is down, and returns the log in the console format
  # and the events of these processes. A process writes its crash report before it is down.
  defp crash(pids, fun) do
    handler = :mqtt_lens_error_info_test
    :ok = :logger.add_handler(handler, __MODULE__, %{config: %{test_pid: self()}})
    refs = for pid <- pids, do: {pid, Process.monitor(pid)}

    log =
      try do
        capture_log(fn ->
          fun.()
          for {pid, ref} <- refs, do: assert_receive({:DOWN, ^ref, :process, ^pid, _}, 2_000)
        end)
      after
        :logger.remove_handler(handler)
      end

    {log, events(pids, [])}
  end

  defp events(pids, acc) do
    receive do
      {:log_event, %{meta: %{pid: pid}} = event} ->
        events(pids, if(pid in pids, do: [event | acc], else: acc))
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_clean_report({log, events}, line) do
    refute_leak(log)
    assert events != [], "no crash report of the process:\n#{log}"
    refute_leak(dump(events))

    # The crash stays visible: type, module, function and line.
    assert log =~ "(ArgumentError)"
    assert log =~ "log_filter_error_info_test.exs:#{line}: #{inspect(Builder)}.build/2"
  end

  defp run_filter(event) do
    found =
      Enum.find(:logger.get_primary_config().filters, fn {_id, {fun, _arg}} ->
        Function.info(fun, :module) == {:module, MqttLens.LogFilter}
      end)

    assert {_id, {fun, arg}} = found, "MqttLens.LogFilter is not a primary logger filter"
    fun.(event, arg)
  end

  defp event(report) do
    %{
      level: :error,
      msg: {:report, report},
      meta: %{pid: self(), time: :logger.timestamp(), gl: Process.group_leader()}
    }
  end

  defp server_event(reason, client_info \\ :undefined) do
    event(%{
      label: {:gen_server, :terminate},
      name: self(),
      last_message: :none,
      state: :none,
      log: [],
      reason: reason,
      client_info: client_info,
      process_label: :undefined
    })
  end

  defp statem_event(stack) do
    event(%{
      label: {:gen_statem, :terminate},
      name: self(),
      queue: [],
      postponed: [],
      modules: [Statem],
      callback_mode: :handle_event_function,
      state_enter: false,
      state: :none,
      timeouts: {0, []},
      log: [],
      reason: {:error, :badarg, stack},
      client_info: :undefined,
      process_label: :undefined
    })
  end

  # Each place of a crash report that has a stack.
  defp events_with_stack(stack) do
    [
      gen_server: server_event({:badarg, stack}),
      gen_server_client: server_event(:badarg, {self(), {:client, stack}}),
      gen_statem: statem_event(stack),
      gen_event:
        event(%{
          label: {:gen_event, :terminate},
          handler: Server,
          name: self(),
          last_message: :none,
          state: :none,
          reason: {:badarg, stack}
        }),
      proc_lib:
        event(%{
          label: {:proc_lib, :crash},
          report: [
            [pid: self(), error_info: {:error, :badarg, stack}, current_stacktrace: stack],
            [{:neighbour, [pid: self(), current_stacktrace: stack]}]
          ]
        }),
      supervisor:
        event(%{
          label: {:supervisor, :child_terminated},
          report: [
            supervisor: {:local, :some_supervisor},
            errorContext: :child_terminated,
            reason: {:badarg, stack},
            offender: [pid: self(), id: :child]
          ]
        })
    ]
  end

  defp server_stack(stack) do
    assert %{msg: {:report, %{reason: {:badarg, new}}}} =
             run_filter(server_event({:badarg, stack}))

    new
  end

  defp cause, do: %{cause: {1, :binary, :type, @payload}}

  # --- control ------------------------------------------------------------------------------

  test "control: with no filter, leaks/1 finds the value in the error text of each case" do
    for {kind, value} <- cases() do
      {message, _line} = unfiltered(kind, value)
      assert leaks(message) != [], "leaks/1 finds nothing for #{kind}: #{message}"
    end
  end

  test "control: a random LiveView ID cannot have a part that leaks/1 looks for", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, CrashLive)
    assert "phx-" <> random = view.id
    assert random =~ ~r/\A[A-Za-z0-9_-]+\z/, "the ID has a new alphabet: #{view.id}"

    # Text, and the hex of an ID: a part has 4 bytes, and no 3 bytes in sequence are characters
    # of an ID. (The 8 hex digits of a part are also characters of an ID. No payload can prevent
    # that, but the chance is less than 1 in 10^11 for each ID.)
    refute @payload =~ ~r/[A-Za-z0-9_-]{3}/

    # Numbers: a match can start and end inside a number ("7,74,5" is in "107,74,57").
    ids = Enum.filter(0..255, &(<<&1>> =~ ~r/[A-Za-z0-9_-]/))

    for [first, middle, last] <- @payload |> :binary.bin_to_list() |> windows(3) do
      refute middle in ids and
               Enum.any?(ids, &String.ends_with?("#{&1}", "#{first}")) and
               Enum.any?(ids, &String.starts_with?("#{&1}", "#{last}")),
             "a random ID can have the numbers #{first},#{middle},#{last}"
    end

    # @number has more digits than an ID has characters.
    assert length(Integer.digits(@number)) > byte_size(random)
  end

  # --- criterion 1 --------------------------------------------------------------------------

  describe "location of a stack frame (criterion 1)" do
    test "it keeps only file, line and the error_info module" do
      location = [
        function: @payload,
        file: ~c"lib/x.ex",
        line: 7,
        column: 3,
        error_info:
          Map.merge(cause(), %{
            module: :erl_erts_errors,
            function: :format_bs_fail,
            pretty_printer: @payload
          }),
        other: @payload
      ]

      expected = [
        error_info: %{module: :erl_erts_errors},
        file: ~c"lib/x.ex",
        line: 7
      ]

      stack = [
        {Some.Module, :put, 2, location},
        {Some.Module, :put, [@payload, 1], location},
        {&String.length/1, 1, location},
        {&String.length/1, [@payload], location}
      ]

      assert [
               {Some.Module, :put, 2, first},
               {Some.Module, :put, 2, second},
               {_, 1, third},
               {_, 1, fourth}
             ] = server_stack(stack)

      for new <- [first, second, third, fourth], do: assert(Enum.sort(new) == expected)
    end

    test "no key is added to a location with no error_info" do
      stack = [
        {Some.Module, :put, 2, [file: ~c"lib/x.ex", line: 7]},
        {Some.Module, :get, 1, []}
      ]

      assert server_stack(stack) == stack
    end

    test "each stack in a crash report loses the cause" do
      info = Map.put(cause(), :module, :erl_erts_errors)
      stack = [{Some.Module, :put, 2, [file: ~c"lib/x.ex", line: 7, error_info: info]}]

      for {name, event} <- events_with_stack(stack) do
        assert %{msg: {:report, report}} = run_filter(event), "no report for #{name}"
        text = dump(report)
        assert leaks(text) == [], "#{name} has a part of the payload:\n#{text}"
        # The frame stays in the report.
        assert text =~ "Some.Module", "#{name} has no frame:\n#{text}"
      end
    end
  end

  # --- criteria 2 and 3 ---------------------------------------------------------------------

  describe "crash on a failed binary construction (criteria 2 and 3)" do
    test "a GenServer logs no payload byte, and the report names the place" do
      for {kind, value} <- cases() do
        {_message, line} = unfiltered(kind, value)
        {:ok, pid} = GenServer.start(Server, nil)

        [pid]
        |> crash(fn -> catch_exit(GenServer.call(pid, {:build, kind, value})) end)
        |> assert_clean_report(line)
      end
    end

    test "a gen_statem logs no payload byte, and the report names the place" do
      {_message, line} = unfiltered(:concat, cases()[:concat])
      {:ok, pid} = :gen_statem.start(Statem, nil, [])

      [pid]
      |> crash(fn -> catch_exit(:gen_statem.call(pid, {:build, :concat, cases()[:concat]})) end)
      |> assert_clean_report(line)
    end

    test "a GenServer that calls the crashed process logs no payload byte" do
      {:ok, pid} = GenServer.start(Server, nil)
      {:ok, caller} = GenServer.start(Server, nil)
      request = {:build, :concat, cases()[:concat]}

      {log, events} =
        crash([pid, caller], fn ->
          catch_exit(GenServer.call(caller, {:forward, pid, request}))
        end)

      refute_leak(log)
      refute_leak(dump(events))
      assert Enum.any?(events, &(&1.meta.pid == caller)), "no crash report of the caller:\n#{log}"
    end

    test "a LiveView that crashes in handle_info logs no payload byte", %{conn: conn} do
      Process.flag(:trap_exit, true)

      for {kind, value} <- cases() do
        {_message, line} = unfiltered(kind, value)
        {:ok, view, _html} = live_isolated(conn, CrashLive)

        [view.pid]
        |> crash(fn -> send(view.pid, {:build, kind, value}) end)
        |> assert_clean_report(line)
      end
    end

    test "a LiveView that crashes in handle_event logs no payload byte", %{conn: conn} do
      Process.flag(:trap_exit, true)
      {_message, line} = unfiltered(:concat, cases()[:concat])
      {:ok, view, _html} = live_isolated(conn, CrashLive)
      send(view.pid, {:put, cases()[:concat]})

      [view.pid]
      |> crash(fn -> catch_exit(render_hook(view, "build", %{})) end)
      |> assert_clean_report(line)
    end
  end

  # --- criterion 4 --------------------------------------------------------------------------

  describe "unknown shape (criterion 4)" do
    # The filter catches its own errors and then drops the event (:stop). Thus a dropped event
    # is an error here: the crash would not be visible.
    defp assert_reports_without_value(stack) do
      for {name, event} <- events_with_stack(stack) do
        result = run_filter(event)

        assert %{msg: {:report, report}} = result,
               "#{name}: no report for #{inspect(stack)}, got #{inspect(result)}"

        text = dump(report)
        assert leaks(text) == [], "#{name} has a part of the payload:\n#{text}"
      end
    end

    test "of a location" do
      locations = [
        @payload,
        :odd,
        {:line, @payload},
        %{line: 1, cause: @payload},
        [@payload],
        [{:line, 1} | @payload],
        [{:line, 1, @payload}],
        [{@payload, 1}],
        [line: @payload],
        [line: [@payload]],
        [file: @payload],
        [file: [@payload]],
        [file: [?a | @payload]],
        [file: {:odd, @payload}],
        [error_info: @payload],
        [error_info: [cause: @payload]],
        [error_info: {:odd, @payload}],
        [error_info: cause()],
        [error_info: %{module: @payload}],
        [error_info: %{module: {:odd, @payload}}],
        [error_info: %{@payload => 1, module: :erl_erts_errors}]
      ]

      for location <- locations do
        assert_reports_without_value([{Some.Module, :put, 2, location}])
        assert_reports_without_value([{Some.Module, :put, [@payload, 1], location}])
        assert_reports_without_value([{&String.length/1, 1, location}])
      end
    end

    test "of a frame" do
      frames = [
        @payload,
        {@payload},
        {Some.Module, @payload},
        {@payload, :put, 2, []},
        {Some.Module, @payload, 2, []},
        {Some.Module, :put, @payload, []},
        {Some.Module, :put, [1 | @payload], []},
        {@payload, 1, []},
        {{:odd, @payload}, 1, []},
        {&String.length/1, @payload, []},
        {&String.length/1, [1 | @payload], []},
        {Some.Module, :put, 2, [], @payload},
        [Some.Module, :put, 2, @payload]
      ]

      for frame <- frames do
        assert_reports_without_value([frame])
        assert_reports_without_value([{Some.Module, :get, 1, [line: 1]}, frame])
      end
    end
  end
end
