defmodule MqttLens.LogFilterLabelsTest do
  @moduledoc """
  Tests of `MqttLens.LogFilter` for process labels and for messages that a supervisor does not
  expect (ml-rre, T17).

  A process label (`Process.set_label/1`) and a message can hold any value.

  Contract:

    * The crash report of a GenServer, a gen_statem and a gen_event shows the process label only
      if it is an atom. Any other label becomes `:redacted`. `:undefined` (no label) stays, and
      thus a process with no label gives the same line as before.
    * The error of a supervisor about an unexpected message has no part of the message. Its text
      has "unexpected message" and names the supervisor: the pid or the registered atom name.
    * An unknown shape does not make the filter raise and does not drop the event. The event has
      no unknown value.

  The tests get the unchanged events of real processes with a primary filter of their own. Then
  they run a copy of the primary filter list, in which the translator has `sasl: false` or
  `sasl: true` (the effect of `handle_sasl_reports`), and format the result with the formatter
  of the application. The log of the real handler is also examined.

  Spec: architecture/observability.md ("Crash reports and library log events (T17)").
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  # Text and bytes that are not UTF-8. Only test data.
  @marker "Zq7#VxW!kJ9" <> <<207, 1, 2, 3, 228, 246>>
  @text_marker "Zq7#VxW!kJ9"
  @atom_marker :zq7_marker_atom
  @number_marker 77_000_111_000_777

  @capture :mqtt_lens_log_filter_labels_test
  @registry MqttLens.LogFilterLabelsTest.Registry

  @kinds [:gen_server, :gen_statem, :gen_event]

  # --- processes ----------------------------------------------------------------------------

  defmodule Server do
    @moduledoc false
    use GenServer

    @impl true
    def init(label) do
      Process.set_label(label)
      {:ok, nil}
    end

    @impl true
    def handle_cast(:stop, state), do: {:stop, :boom, state}
  end

  defmodule Statem do
    @moduledoc false
    @behaviour :gen_statem

    @impl true
    def callback_mode, do: :handle_event_function

    @impl true
    def init(label) do
      Process.set_label(label)
      {:ok, :ready, nil}
    end

    @impl true
    def handle_event(:cast, :stop, _state, _data), do: {:stop, :boom}
  end

  defmodule EventHandler do
    @moduledoc false
    @behaviour :gen_event

    # It runs in the process of the event manager.
    @impl true
    def init(label) do
      Process.set_label(label)
      {:ok, nil}
    end

    @impl true
    def handle_event(:stop, _state), do: exit(:boom)

    @impl true
    def handle_call(_request, state), do: {:ok, :ok, state}
  end

  # --- events of real processes -------------------------------------------------------------

  @doc false
  # A primary filter. It runs before all other filters, in the process that makes the event.
  # It sends the events of the processes that the test process started.
  def capture(event, test_pid) do
    if test_pid in Process.get(:"$ancestors", []), do: send(test_pid, {:otp_event, event})
    :ignore
  end

  # Runs `fun`. Returns the unchanged events and the log of the real handler. When `fun`
  # returns, the processes must have made their events.
  defp otp_events(fun) do
    Process.flag(:trap_exit, true)
    :ok = :logger.add_primary_filter(@capture, {&__MODULE__.capture/2, self()})

    log =
      try do
        capture_log(fun)
      after
        :logger.remove_primary_filter(@capture)
      end

    {flush([]), log}
  end

  defp flush(acc) do
    receive do
      {:otp_event, event} -> flush([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A process of this kind sets the label and then stops with :boom.
  defp crash(kind, label) do
    {events, log} =
      otp_events(fn ->
        {:ok, pid} = start(kind, label)
        ref = Process.monitor(pid)
        stop(kind, pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
      end)

    crash = Enum.find(events, &match?(%{msg: {:report, %{label: {^kind, :terminate}}}}, &1))
    assert crash, "no crash report of #{kind}"
    assert {:process_label, report(crash).process_label} == {:process_label, label}
    %{crash: crash, events: events, log: log}
  end

  defp start(:gen_server, label), do: GenServer.start_link(Server, label)
  defp start(:gen_statem, label), do: :gen_statem.start_link(Statem, label, [])

  defp start(:gen_event, label) do
    {:ok, pid} = :gen_event.start_link()
    :ok = :gen_event.add_handler(pid, EventHandler, label)
    {:ok, pid}
  end

  defp stop(:gen_server, pid), do: GenServer.cast(pid, :stop)
  defp stop(:gen_statem, pid), do: :gen_statem.cast(pid, :stop)

  # The event manager continues after the crash of a handler.
  defp stop(:gen_event, pid) do
    :ok = :gen_event.sync_notify(pid, :stop)
    :ok = :gen_event.stop(pid)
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

  # The line that the formatter of the application writes. It is empty if a filter stops the
  # event. `sasl` has the value of handle_sasl_reports.
  defp console(event, sasl) do
    filters =
      Enum.map(:logger.get_primary_config().filters, fn
        {id, {fun, %{sasl: _, translators: _} = config}} -> {id, {fun, %{config | sasl: sasl}}}
        other -> other
      end)

    assert Enum.any?(filters, &match?({_id, {_fun, %{sasl: ^sasl}}}, &1)), "no translator"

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

  # If the formatter raises, the handler of OTP writes a line with the complete message.
  defp format(module, event, config) do
    text(module.format(event, config))
  rescue
    _ -> "FORMATTER CRASH: " <> dump(event.msg)
  end

  # The formatter of OTP uses the report callback of the event.
  defp otp_line(event, single_line),
    do: format(:logger_formatter, filtered(event), %{single_line: single_line})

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

  # The parts of the markers in the text: as text, as a number list and as hex.
  defp leaks(text) do
    compact = String.replace(text, ~r/\s/, "")
    bytes = :binary.bin_to_list(@marker)
    plain = for chunk <- windows(bytes, 4), do: {text, :binary.list_to_bin(chunk)}
    numbers = for chunk <- windows(bytes, 3), do: {compact, Enum.join(chunk, ",")}
    other = for value <- [@atom_marker, @number_marker], do: {text, to_string(value)}

    hex =
      for chunk <- windows(bytes, 4), case <- [:upper, :lower] do
        {compact, chunk |> :binary.list_to_bin() |> Base.encode16(case: case)}
      end

    for {where, part} <- plain ++ numbers ++ hex ++ other,
        :binary.match(where, part) != :nomatch,
        do: part
  end

  defp windows(bytes, size), do: Enum.chunk_every(bytes, size, 1, :discard)

  defp refute_leak(text), do: assert(leaks(text) == [], "a part of a marker is in:\n#{text}")

  # No marker in the event that a handler gets, and in no log line.
  defp assert_no_marker(event) do
    refute_leak(dump(filtered(event)))
    for sasl <- [false, true], do: refute_leak(console(event, sasl))
    for single_line <- [false, true], do: refute_leak(otp_line(event, single_line))
  end

  defp report(%{msg: {:report, report}}), do: report

  # Values of different types that are not atoms. Each has a marker.
  defp values do
    [
      @marker,
      @text_marker,
      String.to_charlist(@text_marker),
      @number_marker,
      {:user, @marker},
      {@atom_marker, 1},
      %{topic: @marker},
      %{@marker => 1},
      [password: @marker],
      [:odd | @marker],
      %URI{host: @marker},
      %RuntimeError{message: @marker}
    ]
  end

  # --- criteria 1 and 3: process labels -----------------------------------------------------

  describe "process label (criteria 1 and 3)" do
    for kind <- @kinds do
      test "#{kind}: a label that is not an atom becomes :redacted" do
        for label <- values() do
          %{crash: crash, events: events, log: log} = crash(unquote(kind), label)

          for event <- events, do: assert_no_marker(event)
          refute_leak(log)
          assert report(filtered(crash)).process_label == :redacted

          for text <- [log, console(crash, false), console(crash, true)] do
            assert text =~ "Process Label: :redacted"
            assert text =~ " terminating"
          end
        end
      end

      test "#{kind}: a label with no marker, but not an atom, becomes :redacted" do
        for label <- [1, 1.5, "", [], {}, %{}, self(), make_ref(), {:some, :atoms}] do
          event = crash_event(unquote(kind), %{process_label: label})
          assert {label, report(filtered(event)).process_label} == {label, :redacted}
        end
      end

      # A control test: it is successful before the change too.
      test "#{kind}: a label that is an atom stays" do
        for label <- [:some_worker, Some.Worker, nil, true] do
          %{crash: crash, log: log} = crash(unquote(kind), label)
          assert report(filtered(crash)).process_label == label

          for text <- [log, console(crash, false), console(crash, true)],
              do: assert(text =~ "Process Label: #{inspect(label)}")
        end
      end

      # A control test: it is successful before the change too.
      test "#{kind}: a process with no label has no label line" do
        %{crash: crash, log: log} = crash(unquote(kind), :undefined)
        assert report(filtered(crash)).process_label == :undefined
        lines = [log, console(crash, false), console(crash, true)]

        for text <- lines ++ [otp_line(crash, false), otp_line(crash, true)] do
          assert text =~ ~r/terminating|crashed/
          refute text =~ ~r/process label|label:/i
        end
      end

      test "#{kind}: only the label changes" do
        %{crash: crash} = crash(unquote(kind), {:user, @marker})
        no_label = %{crash | msg: {:report, %{report(crash) | process_label: :undefined}}}
        {new, expected} = {filtered(crash), filtered(no_label)}
        assert report(new) == %{report(expected) | process_label: :redacted}
        assert Map.delete(new, :msg) == Map.delete(expected, :msg)
      end
    end
  end

  # --- criteria 2 and 3: unexpected messages ------------------------------------------------

  # Starts a supervisor of this kind. OTP and Elixir give these options to the process.
  defp start_sup(Supervisor, opts),
    do: Supervisor.start_link([], [strategy: :one_for_one] ++ opts)

  defp start_sup(DynamicSupervisor, opts), do: DynamicSupervisor.start_link(opts)
  defp start_sup(Task.Supervisor, opts), do: Task.Supervisor.start_link(opts)

  # Sends the messages to a new supervisor. Returns its pid, one event for each message, and
  # the log.
  defp unexpected(kind, opts, messages) do
    {events, log} =
      otp_events(fn ->
        {:ok, sup} = start_sup(kind, opts)
        for message <- messages, do: send(sup, message)
        # The answer comes after the supervisor read all messages.
        assert %{active: 0} = Supervisor.count_children(sup)
        send(self(), {:sup, sup})
        Supervisor.stop(sup)
      end)

    assert_received {:sup, sup}
    assert length(events) == length(messages), "control: one event for each message"

    for {event, message} <- Enum.zip(events, messages) do
      assert leaks(dump(message)) != [], "control: no marker in the message"
      assert leaks(dump(event.msg)) != [], "control: no marker in the event"
    end

    {sup, events, log}
  end

  # The number in the text of a pid is the same in Elixir and in Erlang: <0.1.0>.
  defp names(pid, nil), do: [pid |> :erlang.pid_to_list() |> List.to_string()]
  defp names(pid, name), do: [inspect(name) | names(pid, nil)]

  defp assert_useful(text, pid, name) do
    assert text =~ ~r/unexpected message/i
    assert text =~ "Supervisor"
    assert Enum.any?(names(pid, name), &(text =~ &1)), "no name of the supervisor in:\n#{text}"
  end

  defp assert_unexpected(event, pid, name) do
    assert_no_marker(event)
    assert %{level: :error, meta: %{pid: ^pid}} = filtered(event)
    for sasl <- [false, true], do: assert_useful(console(event, sasl), pid, name)
    for single_line <- [false, true], do: assert_useful(otp_line(event, single_line), pid, name)
  end

  describe "unexpected message (criteria 2 and 3)" do
    for kind <- [Supervisor, DynamicSupervisor, Task.Supervisor] do
      test "#{inspect(kind)}: the log has no part of the message" do
        messages =
          values() ++ [@atom_marker, {make_ref(), @marker}, {:"$gen_odd", self(), @marker}]

        {sup, events, log} = unexpected(unquote(kind), [], messages)

        for event <- events, do: assert_unexpected(event, sup, nil)
        refute_leak(log)
        assert length(Regex.scan(~r/unexpected message/i, log)) == length(messages)
        assert_useful(log, sup, nil)
      end

      test "#{inspect(kind)}: a supervisor with an atom name" do
        name = :mqtt_lens_labels_test_sup
        {sup, [event], log} = unexpected(unquote(kind), [name: name], [@marker])
        assert_unexpected(event, sup, name)
        refute_leak(log)
        assert_useful(log, sup, name)
      end

      test "#{inspect(kind)}: the log does not show a name that is not an atom" do
        start_supervised!({Registry, keys: :unique, name: @registry})

        for name <- [
              {:via, Registry, {@registry, {:sup, @marker}}},
              {:global, {System.unique_integer([:positive]), @marker}}
            ] do
          {sup, [event], log} = unexpected(unquote(kind), [name: name], [{:odd, @marker}])
          assert_unexpected(event, sup, nil)
          refute_leak(log)
          assert_useful(log, sup, nil)
        end
      end
    end
  end

  # --- criterion 4: unknown shapes ----------------------------------------------------------

  defp event(msg, meta) do
    base = %{pid: self(), time: :logger.timestamp(), gl: Process.group_leader()}
    %{level: :error, msg: msg, meta: Map.merge(base, meta)}
  end

  @callbacks [
    gen_server: &:gen_server.format_log/2,
    gen_statem: &:gen_statem.format_log/2,
    gen_event: &:gen_event.format_log/2
  ]

  defp crash_event(kind, report) do
    report = Map.merge(%{label: {kind, :terminate}, name: self(), reason: :boom}, report)
    event({:report, report}, %{domain: [:otp], report_cb: @callbacks[kind]})
  end

  @supervisor_format ~c"Supervisor received unexpected message: ~tp~n"

  defp supervisor_event(args) do
    event({@supervisor_format, args}, %{
      domain: [:otp],
      error_logger: %{tag: :error},
      mfa: {:supervisor, :handle_info, 2}
    })
  end

  defp dynamic_event(report) do
    event({:report, report}, %{
      domain: [:otp, :elixir],
      error_logger: %{tag: :error_msg},
      report_cb: &DynamicSupervisor.format_report/1
    })
  end

  defp drop_meta(event, keys), do: %{event | meta: Map.drop(event.meta, keys)}

  describe "unknown shape (criterion 4)" do
    test "of a crash report with a label" do
      for kind <- @kinds, label <- values() do
        full = crash_event(kind, %{process_label: label})
        bare = %{full | msg: {:report, %{label: {kind, :terminate}, process_label: label}}}

        for event <- [full, bare, drop_meta(full, [:pid, :time, :gl]), %{bare | meta: %{}}] do
          assert_no_marker(event)
          assert report(filtered(event)).process_label == :redacted
        end
      end
    end

    # A control test: it is successful before the change too.
    test "a crash report that has no label entry gets none" do
      for kind <- @kinds do
        refute Map.has_key?(report(filtered(crash_event(kind, %{}))), :process_label)
      end
    end

    test "of the error of a Supervisor" do
      event = supervisor_event([@marker])

      events = [
        drop_meta(event, [:pid]),
        drop_meta(event, [:error_logger, :domain]),
        %{event | meta: %{event.meta | pid: @marker}},
        supervisor_event([]),
        supervisor_event([@marker, {:odd, @marker}])
      ]

      for event <- events do
        refute_leak(dump(filtered(event).msg))
        for sasl <- [false, true], do: refute_leak(console(event, sasl))
        assert console(event, false) =~ ~r/unexpected message/i
      end
    end

    test "of the error of a DynamicSupervisor" do
      label = {DynamicSupervisor, :unexpected_msg}
      event = dynamic_event(%{label: label, report: %{msg: @marker}})

      reports = [
        %{label: label},
        %{label: label, report: @marker},
        %{label: label, report: [msg: @marker]},
        %{label: label, report: %{odd: @marker}},
        %{label: label, report: %{msg: 1, odd: @marker}},
        %{label: label, report: %{msg: 1}, odd: @marker}
      ]

      for event <- [drop_meta(event, [:pid]) | Enum.map(reports, &dynamic_event/1)] do
        assert_no_marker(event)
        assert console(event, false) =~ ~r/unexpected message/i
      end
    end

    # A control test: it is successful before the change too.
    test "of the event" do
      label = {DynamicSupervisor, :unexpected_msg}

      events = [
        %{level: :error, msg: {@supervisor_format, :odd}, meta: %{}},
        %{level: :error, msg: {@supervisor_format, [1 | 2]}, meta: %{}},
        %{level: :error, msg: {@supervisor_format, [1]}, meta: :odd},
        %{level: :error, msg: {:report, %{label: label}}, meta: :odd},
        %{level: :error, msg: {:report, [label: label]}, meta: %{}}
      ]

      for event <- events do
        result = log_filter().(event)
        assert result in [:stop, :ignore] or is_map(result), "bad result for #{inspect(event)}"
      end
    end
  end

  # --- criterion 5: control tests -----------------------------------------------------------

  describe "other log events (criterion 5)" do
    test "they do not change" do
      other = %{domain: [:elixir], mfa: {Some.Module, :run, 1}}

      events = [
        event({:string, "Supervisor received unexpected message: none"}, other),
        event({:string, "a line"}, other),
        event({~c"a format: ~p~n", [{:some, "value"}]}, other),
        event({:report, %{msg: "text", process_label: {:some, "value"}}}, other),
        event({:report, [process_label: {:some, "value"}]}, other),
        event({:report, %{label: {Some.Module, :event}, report: %{msg: "value"}}}, other)
      ]

      for event <- events, do: assert(filtered(event) == event)
    end
  end
end
