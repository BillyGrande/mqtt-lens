defmodule MqttLens.LogFilterSupervisorTest do
  @moduledoc """
  Tests of `MqttLens.LogFilter` for the reports of a supervisor (ml-irg, T17).

  A supervisor report describes the child in the entry `offender` (progress report: `started`).
  The entry has the start arguments (`mfargs`, or `mfa` from `supervisor_bridge`) and the id of
  the child. The report also has the name of the supervisor. Each of these can hold any value.

  Contract:

    * The number of arguments replaces the start arguments. A dynamic supervisor does not keep
      the arguments of a `:temporary` child, so there the number can be `:undefined`.
    * An id that is not an atom, and a name that is not an atom, lose their value.
    * All other parts stay. The keys and their order stay too: the Elixir translator and the
      report callbacks of OTP match on them.
    * An unknown shape does not make the filter raise and does not drop the report. The report
      has no unknown value.

  With `handle_sasl_reports: false` (all envs) the translator stops the reports after
  `LogFilter`. These tests do not change that setting. They get the unchanged events that real
  supervisors make, with a primary filter of their own. Then they run a copy of the primary
  filter list, in which the translator has `sasl: true`, and format the result.

  Out of scope: messages that a supervisor does not expect, and process labels.

  Spec: architecture/observability.md ("Crash reports and library log events (T17)").
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  # Text and bytes that are not UTF-8. Only test data.
  @marker "Zq7#VxW!kJ9" <> <<207, 1, 2, 3, 228, 246>>

  @capture :mqtt_lens_log_filter_supervisor_test
  @registry MqttLens.LogFilterSupervisorTest.Registry

  # --- processes ----------------------------------------------------------------------------

  defmodule Child do
    @moduledoc false
    use GenServer

    def start_link(arg, opts \\ []), do: GenServer.start_link(__MODULE__, arg, opts)

    def fail(arg), do: {:error, {:no_start, arg}}

    def fail_with_raise(arg), do: raise(ArgumentError, "no start: #{inspect(arg)}")

    # Only the first start is successful. Thus the restart fails.
    def start_once(counter, arg) do
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 1, do: start_link(arg), else: fail(arg)
    end

    @impl true
    def init(arg) do
      Process.flag(:trap_exit, true)
      {:ok, arg}
    end

    @impl true
    def handle_cast({:stop, reason}, state), do: {:stop, reason, state}

    # A shutdown with another reason than :shutdown gives the report :shutdown_error.
    @impl true
    def terminate(:shutdown, _state), do: exit(:bad_end)
    def terminate(_reason, _state), do: :ok
  end

  defmodule Statem do
    @moduledoc false
    @behaviour :gen_statem

    @impl true
    def callback_mode, do: :handle_event_function

    @impl true
    def init(arg), do: {:ok, :ready, arg}

    @impl true
    def handle_event(:cast, {:stop, reason}, _state, _data), do: {:stop, reason}
  end

  defmodule EventHandler do
    @moduledoc false
    @behaviour :gen_event

    @impl true
    def init(arg), do: {:ok, arg}

    @impl true
    def handle_event({:stop, reason}, _state), do: exit(reason)

    @impl true
    def handle_call(_request, state), do: {:ok, :ok, state}
  end

  defmodule Simple do
    @moduledoc false
    @behaviour :supervisor

    @impl true
    def init(spec), do: {:ok, {%{strategy: :simple_one_for_one, intensity: 1}, [spec]}}
  end

  defmodule Bridge do
    @moduledoc false
    @behaviour :supervisor_bridge

    @impl true
    def init(arg) do
      {:ok, pid} = Child.start_link(arg)
      {:ok, pid, arg}
    end

    @impl true
    def terminate(_reason, _state), do: :ok
  end

  # --- events of real supervisors -----------------------------------------------------------

  @doc false
  # A primary filter. It runs before all other filters, in the process that makes the event.
  # It sends the events of the processes that the test process started.
  def capture(event, test_pid) do
    if test_pid in Process.get(:"$ancestors", []), do: send(test_pid, {:otp_event, event})
    :ignore
  end

  # Runs `fun` and returns the unchanged events. `fun` waits for the events that it causes.
  defp otp_events(fun) do
    modules = [:supervisor, :supervisor_bridge]
    Process.flag(:trap_exit, true)
    :ok = :logger.add_primary_filter(@capture, {&__MODULE__.capture/2, self()})
    # The progress reports have the levels info and debug.
    :ok = :logger.set_module_level(modules, :debug)

    try do
      capture_log(fun)
    after
      :logger.unset_module_level(modules)
      :logger.remove_primary_filter(@capture)
    end

    flush([])
  end

  defp flush(acc) do
    receive do
      {tag, event} when tag in [:otp_event, :seen_event] -> flush([event | acc])
    after
      0 -> acc
    end
  end

  # Waits for an event with this label and keeps it for flush/1.
  defp await(label) do
    assert_receive {:otp_event, %{msg: {:report, %{label: ^label}}} = event}, 2_000
    send(self(), {:seen_event, event})
  end

  defp await_supervisor(contexts), do: for(name <- contexts, do: await({:supervisor, name}))

  defp stop_child(pid), do: GenServer.cast(pid, {:stop, :boom})

  defp stop_supervisor(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :shutdown)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
  end

  # The supervisor report with this context.
  defp find(events, context) do
    found = Enum.find(events, &match?(%{msg: {:report, %{label: {:supervisor, ^context}}}}, &1))
    assert found, "no supervisor report #{inspect(context)}"
    found
  end

  # --- filter and format --------------------------------------------------------------------

  defp log_filter do
    found =
      Enum.find(:logger.get_primary_config().filters, fn {_id, {fun, _arg}} ->
        Function.info(fun, :module) == {:module, MqttLens.LogFilter}
      end)

    assert {_id, {fun, arg}} = found, "MqttLens.LogFilter is not a primary logger filter"
    &fun.(&1, arg)
  end

  # The filter catches its own errors and then drops the event (:stop). Thus :stop is an error.
  defp filtered(event) do
    case log_filter().(event) do
      :ignore -> event
      %{} = new -> new
      other -> flunk("the filter gives #{inspect(other)} for #{inspect(event.msg)}")
    end
  end

  # The line in the console format, as with handle_sasl_reports: true. It is empty if the
  # translator has no line for the shape.
  defp console(event) do
    filters =
      Enum.map(:logger.get_primary_config().filters, fn
        {id, {fun, %{sasl: _, translators: _} = config}} -> {id, {fun, %{config | sasl: true}}}
        other -> other
      end)

    assert Enum.any?(filters, &match?({_id, {_fun, %{sasl: true}}}, &1)), "no translator"

    result =
      Enum.reduce_while(filters, event, fn {_id, {fun, arg}}, event ->
        case fun.(event, arg) do
          :ignore -> {:cont, event}
          %{} = new -> {:cont, new}
          :stop -> {:halt, :stop}
        end
      end)

    {module, config} = Logger.default_formatter(colors: [enabled: false])
    if result == :stop, do: "", else: format(module, result, config)
  end

  # If the formatter raises (a report callback of OTP does this for an unknown shape), the
  # handler of OTP writes a line with the complete message.
  defp format(module, event, config) do
    text(module.format(event, config))
  rescue
    _ -> "FORMATTER CRASH: " <> dump(event.msg)
  end

  # The formatter of OTP uses the report callback of the event.
  defp otp_line(event, single_line) do
    text(:logger_formatter.format(filtered(event), %{single_line: single_line}))
  end

  defp text(chardata) do
    case :unicode.characters_to_binary(chardata) do
      text when is_binary(text) -> text
      _ -> IO.iodata_to_binary(chardata)
    end
  end

  defp dump(term) do
    opts = [limit: :infinity, printable_limit: :infinity, structs: false]

    inspect(term, opts) <>
      "\n" <> inspect(term, [binaries: :as_binaries, charlists: :as_lists] ++ opts)
  end

  # The parts of the marker in the text: as text, as a number list and as hex.
  defp leaks(text) do
    compact = String.replace(text, ~r/\s/, "")
    bytes = :binary.bin_to_list(@marker)
    plain = for chunk <- windows(bytes, 4), do: {text, :binary.list_to_bin(chunk)}
    numbers = for chunk <- windows(bytes, 3), do: {compact, Enum.join(chunk, ",")}

    hex =
      for chunk <- windows(bytes, 4), case <- [:upper, :lower] do
        {compact, chunk |> :binary.list_to_bin() |> Base.encode16(case: case)}
      end

    for {where, part} <- plain ++ numbers ++ hex, :binary.match(where, part) != :nomatch, do: part
  end

  defp windows(bytes, size), do: Enum.chunk_every(bytes, size, 1, :discard)

  defp refute_leak(text), do: assert(leaks(text) == [], "a part of the marker is in:\n#{text}")

  # No marker in the event that a handler gets, and in no log line.
  defp assert_no_marker(event) do
    refute_leak(dump(filtered(event)))
    refute_leak(console(event))
    refute_leak(otp_line(event, false))
    refute_leak(otp_line(event, true))
  end

  # --- comparison of a supervisor report before and after the filter ------------------------

  defp report(%{msg: {:report, %{report: report}}}), do: report

  defp child(event), do: report(event)[:offender] || report(event)[:started]

  # The report has a marker before the filter, and has all its other parts after the filter.
  defp assert_reduced(event) do
    assert leaks(dump(report(event))) != [], "control: no marker in #{inspect(event.msg)}"
    assert_no_marker(event)

    {old, new} = {report(event), report(filtered(event))}
    assert Keyword.keys(new) == Keyword.keys(old)
    assert new[:errorContext] == old[:errorContext]

    {old, new} = {child(event), child(filtered(event))}
    assert Keyword.keys(new) == Keyword.keys(old)
    for {key, value} <- old, do: assert_entry(key, value, new[key])

    # The translator and the report callback of OTP can format the report.
    assert console(event) =~ " of Supervisor "

    for single_line <- [false, true] do
      line = otp_line(event, single_line)
      refute line =~ "REPORT_CB", line
      refute line =~ "FORMATTER", line
    end
  end

  defp assert_entry(key, {module, function, args}, new) when key in [:mfargs, :mfa] do
    assert {^module, ^function, number} = new

    if is_list(args) and not List.improper?(args),
      do: assert(number == length(args)),
      else: assert(number == :undefined or is_integer(number))
  end

  defp assert_entry(:id, id, new) when not is_atom(id), do: refute(new == id)
  defp assert_entry(key, value, new), do: assert({key, new} == {key, value})

  # --- criteria 1 and 2: Supervisor ---------------------------------------------------------

  # Start arguments of different types. Each has the marker.
  defp args do
    [
      @marker,
      String.to_charlist("Zq7#VxW!kJ9"),
      %{topic: @marker, list: [1, {:payload, @marker}]},
      [password: @marker],
      %URI{host: @marker}
    ]
  end

  defp via(value), do: {:via, Registry, {@registry, value}}

  describe "Supervisor (criteria 1, 2 and 4)" do
    test "progress, child_terminated, start_error and shutdown: marker as argument and id" do
      for arg <- args(), id <- [:some_child, {:child, @marker}, @marker] do
        start = {Child, :start_once, [:counters.new(1, []), arg]}

        events =
          otp_events(fn ->
            {:ok, sup} =
              Supervisor.start_link([%{id: id, start: start}],
                strategy: :one_for_one,
                max_restarts: 1
              )

            [{^id, pid, _, _}] = Supervisor.which_children(sup)
            stop_child(pid)
            await_supervisor([:progress, :child_terminated, :start_error, :shutdown])
          end)

        for context <- [:progress, :child_terminated, :start_error, :shutdown] do
          event = find(events, context)
          assert_reduced(event)
          assert child(filtered(event))[:mfargs] == {Child, :start_once, 2}
          assert console(event) =~ "#{inspect(Child)}.start_once/2"
        end

        # All events, also the crash report of the child.
        for event <- events, do: assert_no_marker(event)
      end
    end

    test "shutdown_error" do
      spec = %{id: {:child, @marker}, start: {Child, :start_link, [@marker]}, shutdown: 1_000}

      events =
        otp_events(fn ->
          {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
          stop_supervisor(sup)
        end)

      event = find(events, :shutdown_error)
      assert_reduced(event)
      assert child(filtered(event))[:mfargs] == {Child, :start_link, 1}
      assert child(filtered(event))[:shutdown] == 1_000
      assert report(filtered(event))[:reason] == :bad_end
      for event <- events, do: assert_no_marker(event)
    end

    test "start_error of the first start: an error value and an exception" do
      for function <- [:fail, :fail_with_raise] do
        spec = %{id: Child, start: {Child, function, [@marker]}}

        events =
          otp_events(fn ->
            assert {:error, _} = Supervisor.start_link([spec], strategy: :one_for_one)
            await_supervisor([:start_error])
          end)

        event = find(events, :start_error)
        assert_reduced(event)
        assert child(filtered(event))[:mfargs] == {Child, function, 1}
        for event <- events, do: assert_no_marker(event)
      end
    end

    test "the name of a supervisor that is a child of a supervisor" do
      start_supervised!({Registry, keys: :unique, name: @registry})

      for name <- [via(@marker), via({:sup, @marker}), {:global, {:sup, @marker}}] do
        inner = [
          [%{id: :inner_child, start: {Child, :start_link, [@marker]}, restart: :temporary}],
          [strategy: :one_for_one, name: name]
        ]

        spec = %{id: :inner, type: :supervisor, start: {Supervisor, :start_link, inner}}

        events =
          otp_events(fn ->
            {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
            [{:inner, inner_sup, _, _}] = Supervisor.which_children(sup)
            [{:inner_child, pid, _, _}] = Supervisor.which_children(inner_sup)
            stop_child(pid)
            await_supervisor([:progress, :progress, :child_terminated])
          end)

        event = find(events, :child_terminated)
        assert leaks(dump(report(event)[:supervisor])) != [], "control: no marker in the name"
        assert_reduced(event)
        for event <- events, do: assert_no_marker(event)
      end
    end
  end

  # --- criteria 1 and 2: dynamic supervisors ------------------------------------------------

  describe "simple_one_for_one (criteria 1, 2 and 4)" do
    defp start_simple(spec, args) do
      {:ok, sup} = :supervisor.start_link(Simple, spec)
      for arg <- args, do: {:ok, _pid} = :supervisor.start_child(sup, [arg])
      {sup, for({_, pid, _, _} <- :supervisor.which_children(sup), do: pid)}
    end

    # OTP makes no progress report for a child of simple_one_for_one.
    test "a permanent child: child_terminated, start_error and shutdown" do
      start = {Child, :start_once, [:counters.new(1, [])]}

      events =
        otp_events(fn ->
          {_sup, [pid]} = start_simple(%{id: {:id, @marker}, start: start}, [@marker])
          stop_child(pid)
          await_supervisor([:child_terminated, :start_error, :shutdown])
        end)

      for context <- [:child_terminated, :start_error, :shutdown] do
        event = find(events, context)
        assert_reduced(event)
        assert child(filtered(event))[:mfargs] == {Child, :start_once, 2}
      end

      for event <- events, do: assert_no_marker(event)
    end

    test "a temporary child: OTP does not keep its arguments" do
      spec = %{id: {:id, @marker}, start: {Child, :start_link, [@marker]}, restart: :temporary}

      events =
        otp_events(fn ->
          {_sup, [pid]} = start_simple(spec, [[]])
          stop_child(pid)
          await_supervisor([:child_terminated])
        end)

      event = find(events, :child_terminated)
      assert {Child, :start_link, :undefined} = child(event)[:mfargs]
      assert_reduced(event)
      assert console(event) =~ "#{inspect(Child)}.start_link/"
      for event <- events, do: assert_no_marker(event)
    end

    test "shutdown_error has the number of children in place of the pid" do
      spec = %{id: {:id, @marker}, start: {Child, :start_link, [@marker]}}

      events =
        otp_events(fn ->
          {sup, [_, _]} = start_simple(spec, [[], []])
          stop_supervisor(sup)
        end)

      event = find(events, :shutdown_error)
      assert child(event)[:nb_children] == 2
      assert_reduced(event)
      assert console(event) =~ "Number: 2"
      for event <- events, do: assert_no_marker(event)
    end
  end

  describe "DynamicSupervisor (criteria 1, 2 and 4)" do
    defp start_dynamic(spec, opts) do
      {:ok, sup} = DynamicSupervisor.start_link([strategy: :one_for_one, max_restarts: 1] ++ opts)
      {:ok, pid} = DynamicSupervisor.start_child(sup, spec)
      {sup, pid}
    end

    test "child_terminated, start_error and shutdown, with extra_arguments" do
      start = {Child, :start_once, [@marker]}

      events =
        otp_events(fn ->
          {_sup, pid} =
            start_dynamic(%{id: @marker, start: start}, extra_arguments: [:counters.new(1, [])])

          stop_child(pid)
          await_supervisor([:child_terminated, :start_error, :shutdown])
        end)

      for context <- [:child_terminated, :start_error, :shutdown] do
        event = find(events, context)
        assert_reduced(event)
        assert child(filtered(event))[:mfargs] == {Child, :start_once, 2}
      end

      assert {:restarting, pid} = child(filtered(find(events, :start_error)))[:pid]
      assert is_pid(pid)
      for event <- events, do: assert_no_marker(event)
    end

    # DynamicSupervisor adds the atom :undefined to the extra arguments: [marker | :undefined].
    test "a temporary child with extra_arguments has an improper argument list" do
      spec = %{id: :child, start: {Child, :start_link, [[]]}, restart: :temporary}

      events =
        otp_events(fn ->
          {_sup, pid} = start_dynamic(spec, extra_arguments: [@marker])
          stop_child(pid)
          await_supervisor([:child_terminated])
        end)

      event = find(events, :child_terminated)
      assert {Child, :start_link, [@marker | :undefined]} = child(event)[:mfargs]
      assert_reduced(event)
      assert console(event) =~ "#{inspect(Child)}.start_link/"
      for event <- events, do: assert_no_marker(event)
    end

    test "shutdown_error, and a name that is not an atom" do
      start_supervised!({Registry, keys: :unique, name: @registry})

      events =
        otp_events(fn ->
          spec = %{id: :child, start: {Child, :start_link, [@marker]}}
          {sup, _pid} = start_dynamic(spec, name: via(@marker))
          stop_supervisor(sup)
        end)

      event = find(events, :shutdown_error)
      assert leaks(dump(report(event)[:supervisor])) != [], "control: no marker in the name"
      assert_reduced(event)
      for event <- events, do: assert_no_marker(event)
    end
  end

  describe "supervisor_bridge (criteria 1, 2 and 4)" do
    test "progress (key mfa) and error (key mod)" do
      events =
        otp_events(fn ->
          name = {:global, {:bridge, @marker}}
          {:ok, sup} = :supervisor_bridge.start_link(name, Bridge, @marker)
          {:links, links} = Process.info(sup, :links)
          for pid <- links, pid != self(), do: stop_child(pid)
          await_supervisor([:progress, :error])
        end)

      progress = find(events, :progress)
      assert_reduced(progress)
      assert child(filtered(progress))[:mfa] == {Bridge, :init, 1}
      assert console(progress) =~ "#{inspect(Bridge)}.init/1"

      error = find(events, :error)
      assert_reduced(error)
      assert child(filtered(error))[:mod] == Bridge
      assert console(error) =~ "Start Module: #{inspect(Bridge)}"
      for event <- events, do: assert_no_marker(event)
    end
  end

  # --- criterion 2: the name of a child in its own crash report -----------------------------

  describe "the name of a child (criterion 2)" do
    setup do
      start_supervised!({Registry, keys: :unique, name: @registry})
      :ok
    end

    # :global removes the name of a dead process later. Thus each global name is unique.
    defp names do
      [
        via(@marker),
        via({:child, @marker}),
        {:global, {System.unique_integer([:positive]), @marker}}
      ]
    end

    # The events of a named child that stops with :boom.
    defp crash_events(start, label, stop) do
      spec = %{id: :child, start: start, restart: :temporary}

      events =
        otp_events(fn ->
          {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
          [{:child, pid, _, _}] = Supervisor.which_children(sup)
          stop.(pid)
          await(label)
        end)

      crash = Enum.find(events, &match?(%{msg: {:report, %{label: ^label}}}, &1))
      {:report, crash_report} = crash.msg
      assert leaks(dump(crash_report.name)) != [], "control: no marker in the name"
      for event <- events, do: assert_no_marker(event)
      assert console(crash) =~ " terminating"
    end

    test "a GenServer" do
      for name <- names() do
        crash_events(
          {Child, :start_link, [nil, [name: name]]},
          {:gen_server, :terminate},
          &stop_child/1
        )
      end
    end

    test "a gen_statem" do
      for name <- names() do
        crash_events(
          {:gen_statem, :start_link, [name, Statem, nil, []]},
          {:gen_statem, :terminate},
          &:gen_statem.cast(&1, {:stop, :boom})
        )
      end
    end

    test "a gen_event" do
      for name <- names() do
        crash_events({:gen_event, :start_link, [name]}, {:gen_event, :terminate}, fn pid ->
          :ok = :gen_event.add_handler(pid, EventHandler, nil)
          :gen_event.notify(pid, {:stop, :boom})
        end)
      end
    end

    test "an atom name and a pid stay" do
      for name <- [:some_name, self()], label <- [:gen_server, :gen_statem, :gen_event] do
        report = %{label: {label, :terminate}, name: name, reason: :boom}
        event = %{level: :error, msg: {:report, report}, meta: %{pid: self(), time: 0}}
        assert {:report, %{name: ^name, reason: :boom}} = filtered(event).msg
      end
    end
  end

  # --- criteria 1 and 4: the values that stay -----------------------------------------------

  defp event(context, report) do
    %{
      level: :error,
      msg: {:report, %{label: {:supervisor, context}, report: report}},
      meta: %{
        pid: self(),
        time: :logger.timestamp(),
        gl: Process.group_leader(),
        domain: [:otp, :sasl],
        report_cb: &:supervisor.format_log/2
      }
    }
  end

  # Changes values and keeps the order of the keys (Keyword.merge/2 does not).
  defp change(list, changes) do
    Enum.reduce(changes, list, fn {key, value}, list ->
      List.keystore(list, key, 0, {key, value})
    end)
  end

  defp offender(changes \\ []) do
    change(
      [
        pid: self(),
        id: :some_child,
        mfargs: {Child, :start_link, [@marker]},
        restart_type: :permanent,
        significant: false,
        shutdown: 5_000,
        child_type: :worker
      ],
      changes
    )
  end

  defp error_event(changes \\ []) do
    report = [
      supervisor: {:local, :some_sup},
      errorContext: :child_terminated,
      reason: :boom,
      offender: offender()
    ]

    event(:child_terminated, change(report, changes))
  end

  defp progress_event(child),
    do: event(:progress, supervisor: {:local, :some_sup}, started: child)

  describe "the parts that stay (criteria 1 and 4)" do
    test "a full report changes only in the arguments" do
      expected = offender(mfargs: {Child, :start_link, 1})

      assert report(filtered(error_event())) == [
               supervisor: {:local, :some_sup},
               errorContext: :child_terminated,
               reason: :boom,
               offender: expected
             ]

      assert report(filtered(progress_event(offender()))) == [
               supervisor: {:local, :some_sup},
               started: expected
             ]
    end

    test "the console line names the supervisor, the context, the reason and the child" do
      line = console(error_event())
      assert line =~ "Child :some_child of Supervisor :some_sup terminated"
      assert line =~ "** (exit) :boom"
      assert line =~ "Pid: #{inspect(self())}"
      assert line =~ "Start Call: #{inspect(Child)}.start_link/1"
    end

    test "a supervisor name with atoms and pids" do
      names = [
        {:local, :some_sup},
        {:local, Some.Sup},
        {:global, :some_sup},
        {:via, :global, :some_sup},
        {self(), Some.Sup}
      ]

      for name <- names do
        assert report(filtered(error_event(supervisor: name)))[:supervisor] == name
      end
    end

    test "each known value of the child" do
      values = [
        id: :undefined,
        id: Some.Child,
        pid: :undefined,
        pid: {:restarting, self()},
        restart_type: :transient,
        restart_type: :temporary,
        significant: true,
        shutdown: :infinity,
        shutdown: :brutal_kill,
        child_type: :supervisor
      ]

      for {key, value} <- values, build <- [&error_event(offender: &1), &progress_event/1] do
        event = build.(offender([{key, value}]))
        assert {key, child(filtered(event))[key]} == {key, value}
      end
    end

    test "the reason has the same rule as before" do
      stack = [{Some.Module, :put, [@marker, 1], [file: ~c"lib/x.ex", line: 7]}]
      new_stack = [{Some.Module, :put, 2, [file: ~c"lib/x.ex", line: 7]}]

      reasons = [
        {:killed, :killed},
        {{:shutdown, :closed}, {:shutdown, :closed}},
        {{:badarg, stack}, {:badarg, new_stack}},
        {{%RuntimeError{message: @marker}, stack}, {RuntimeError, new_stack}},
        {{:shutdown, @marker}, :redacted},
        {@marker, :redacted}
      ]

      for {old, new} <- reasons do
        assert report(filtered(error_event(reason: old)))[:reason] == new
      end
    end
  end

  # --- criterion 3 --------------------------------------------------------------------------

  describe "unknown shape (criterion 3)" do
    test "of the report" do
      reports = [
        @marker,
        {:odd, @marker},
        %{supervisor: @marker},
        [],
        [@marker],
        [{@marker, 1}],
        [{:odd, @marker}],
        [{:supervisor, :some_sup, @marker}],
        [{:supervisor, {:local, :some_sup}} | @marker],
        [supervisor: {:local, :some_sup}, odd: @marker, offender: offender()],
        [supervisor: {:local, :some_sup}, errorContext: @marker, reason: :boom, offender: []]
      ]

      for context <- [:child_terminated, :progress, :error, :odd], report <- reports do
        assert_no_marker(event(context, report))
      end
    end

    test "of the message map" do
      reports = [
        %{label: {:supervisor, :child_terminated}},
        %{label: {:supervisor, :child_terminated}, odd: @marker},
        %{label: {:supervisor, :progress}, report: [], odd: @marker}
      ]

      for report <- reports, do: assert_no_marker(%{error_event() | msg: {:report, report}})
    end

    test "of the supervisor name" do
      names = [
        @marker,
        [@marker],
        %{name: @marker},
        {:local, @marker},
        {:global, @marker},
        {:via, @marker, :some_sup},
        {:via, Registry, @marker},
        {self(), @marker},
        {@marker, Some.Sup},
        {:local, :some_sup, @marker, 1}
      ]

      for name <- names do
        event = error_event(supervisor: name)
        assert_no_marker(event)
        assert report(filtered(event))[:reason] == :boom
        assert child(filtered(event))[:mfargs] == {Child, :start_link, 1}
        assert_no_marker(event(:progress, supervisor: name, started: offender()))
      end
    end

    test "of the child" do
      children = [
        @marker,
        nil,
        {:odd, @marker},
        %{id: @marker},
        [@marker],
        [{:id, @marker, 1}],
        [{@marker, 1}],
        [{:pid, self()} | @marker],
        [{:pid, self()}, {:id, :some_child}, @marker],
        [pid: self(), odd: @marker]
      ]

      entries =
        for {key, values} <- [
              pid: [@marker, {:restarting, @marker}, {@marker, self()}, [self() | @marker]],
              nb_children: [@marker, [@marker]],
              id: [@marker, [@marker], %{id: @marker}, {:id, @marker}],
              mfargs: odd_mfas(),
              mfa: odd_mfas(),
              mod: [@marker, {Some.Module, @marker}],
              restart_type: [@marker, {:permanent, @marker}],
              significant: [@marker],
              shutdown: [@marker, {:timeout, @marker}],
              child_type: [@marker, [:worker | @marker]]
            ],
            value <- values,
            do: offender([{key, value}])

      for child <- children ++ entries do
        for event <- [error_event(offender: child), progress_event(child)] do
          assert_no_marker(event)
          assert report(filtered(event))[:supervisor] == {:local, :some_sup}
        end

        new = report(filtered(error_event(offender: child)))
        assert {new[:errorContext], new[:reason]} == {:child_terminated, :boom}
      end
    end

    defp odd_mfas do
      [
        @marker,
        [@marker],
        {Child, @marker},
        {Child, :start_link, @marker},
        {Child, :start_link, [1 | @marker]},
        {Child, :start_link, %{arg: @marker}},
        {Child, @marker, []},
        {@marker, :start_link, []},
        {Child, :start_link, [], @marker}
      ]
    end
  end
end
