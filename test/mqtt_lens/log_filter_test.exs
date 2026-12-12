defmodule MqttLens.LogFilterTest do
  @moduledoc """
  Tests of `MqttLens.LogFilter` (ml-mna.6 criterion 9d, T17; owner decision ml-mna.3.6).

  The filter is one global primary logger filter. The application adds it with
  `:logger.add_primary_filter/2` before the ingest supervisor, so it runs before the Elixir
  `:logger_translator` and sees `{:report, map}` messages.

    * Log events with an `mfa` module whose name starts with `emqtt`: the output keeps the
      `msg` text, and has no `data`, `reason` or `stacktrace` value.
    * OTP crash reports (`{:gen_server, :terminate}`, `{:gen_statem, :terminate}`,
      `{:proc_lib, :crash}`) of ALL processes: arity in place of args in each stack frame; the
      reason stays only if it is an atom; an exception becomes its module; any other reason
      becomes `:redacted`. An OTP report of a process with an emqtt callback module loses its
      values too.
    * Other log events are not changed. An event of an unknown shape does not make the
      filter raise.

  The tests use the filter that the application installed (from
  `:logger.get_primary_config/0`), so they do not depend on the function name.

  Spec: architecture/observability.md ("Crash reports and library log events (T17)").
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @topic "SECRET_TOPIC/lf-7f3a9c"
  @payload "SECRET_PAYLOAD-lf-51d2e8"
  @password "SECRET_PASSWORD-lf-0b6c44"
  @secrets [@topic, @payload, @password]

  defp installed_filter do
    found =
      Enum.find(:logger.get_primary_config().filters, fn {_id, {fun, _arg}} ->
        Function.info(fun, :module) == {:module, MqttLens.LogFilter}
      end)

    assert {_id, {fun, arg}} = found, "MqttLens.LogFilter is not a primary logger filter"
    {fun, arg}
  end

  defp run_filter(event) do
    {fun, arg} = installed_filter()
    fun.(event, arg)
  end

  defp refute_secrets(text) do
    for secret <- @secrets do
      refute text =~ secret, "the output has #{inspect(secret)}:\n#{text}"
    end
  end

  defp emqtt_report do
    %{
      msg: "frame_parse_error",
      clientid: "mqtt-lens-test",
      data: <<"\x30\x20", @topic::binary, @payload::binary>>,
      reason: {:malformed_packet, @topic},
      stacktrace: [{:emqtt_frame, :parse, [@payload, %{password: @password}], [line: 1]}]
    }
  end

  defp emqtt_event do
    %{
      level: :error,
      msg: {:report, emqtt_report()},
      meta: %{
        mfa: {:emqtt, :handle_info, 3},
        pid: self(),
        time: :logger.timestamp(),
        gl: Process.group_leader()
      }
    }
  end

  # --- library log events (emqtt) ------------------------------------------------------------

  describe "emqtt log events" do
    test "the output has the msg text and no data, reason or stacktrace value" do
      log =
        capture_log(fn ->
          :logger.log(:error, emqtt_report(), %{mfa: {:emqtt, :handle_info, 3}})
        end)

      assert log =~ "frame_parse_error"
      refute_secrets(log)
    end

    test "an mfa module that starts with emqtt (emqtt_sock) is filtered too" do
      log =
        capture_log(fn ->
          :logger.log(:error, emqtt_report(), %{mfa: {:emqtt_sock, :recv, 2}})
        end)

      assert log =~ "frame_parse_error"
      refute_secrets(log)
    end

    test "the filtered event keeps the level and the mfa" do
      event = emqtt_event()

      case run_filter(event) do
        %{} = out ->
          assert out.level == :error
          assert out.meta.mfa == {:emqtt, :handle_info, 3}
          refute_secrets(inspect(out, limit: :infinity, printable_limit: :infinity))

        :stop ->
          flunk("the filter drops a valid emqtt event; it must keep the msg text")

        :ignore ->
          flunk("the filter does not change an emqtt event with data, reason and stacktrace")
      end
    end
  end

  # --- OTP report of an emqtt process -------------------------------------------------------

  defmodule :emqtt_lens_test_statem do
    @moduledoc false
    @behaviour :gen_statem

    def callback_mode, do: :handle_event_function

    def init({topic, payload, password}) do
      {:ok, :connected, %{topic: topic, payload: payload, password: password}}
    end

    def handle_event({:call, _from}, {:crash, reason}, _state, _data), do: {:stop, reason}
  end

  describe "OTP error report of a process with an emqtt callback module" do
    test "the output has none of the values" do
      log =
        capture_log(fn ->
          {:ok, pid} =
            :gen_statem.start(:emqtt_lens_test_statem, {@topic, @payload, @password}, [])

          ref = Process.monitor(pid)

          catch_exit(
            :gen_statem.call(pid, {:crash, {:frame_error, @topic, @payload, @password}}, 1_000)
          )

          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
          # Logger handlers are asynchronous to the crash; give them time.
          Process.sleep(200)
        end)

      refute_secrets(log)
    end
  end

  # --- crash reports of all processes (owner decision ml-mna.3.6) -------------------------

  defmodule Crasher do
    @moduledoc false
    # No format_status/1: the crash report has the raw state and message, as a GenServer of
    # LiveView or of a library would have.
    use GenServer

    def start(arg), do: GenServer.start(__MODULE__, arg)

    @impl true
    def init(arg), do: {:ok, arg}

    @impl true
    def handle_call({:badarg, topic, payload}, _from, state) do
      # A BIF badarg: :ets.insert/2 on a table that does not exist.
      :ets.insert(:mqtt_lens_log_filter_no_such_table, {topic, payload})
      {:reply, :ok, state}
    end

    def handle_call({:clause, topic, payload}, _from, state) do
      {:reply, only_atoms(topic, payload), state}
    end

    defp only_atoms(a, b) when is_atom(a) and is_atom(b), do: :ok
  end

  defp crash(request) do
    capture_log(fn ->
      {:ok, pid} = Crasher.start(:no_secret_state)
      ref = Process.monitor(pid)
      catch_exit(GenServer.call(pid, request, 1_000))
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      Process.sleep(200)
    end)
  end

  describe "crash report of any GenServer" do
    test "a BIF badarg with a topic and a payload in the args does not log them" do
      log = crash({:badarg, @topic, @payload})

      refute log =~ @topic
      refute log =~ @payload
      # The report is not dropped: the crash stays visible.
      assert log =~ inspect(Crasher)
    end

    test "a private function_clause with a topic and a payload does not log them" do
      log = crash({:clause, @topic, @payload})

      refute log =~ @topic
      refute log =~ @payload
      assert log =~ inspect(Crasher)
    end
  end

  describe "rewrite of crash reports" do
    defp terminate_event(label, reason) do
      %{
        level: :error,
        msg:
          {:report,
           %{
             label: label,
             name: self(),
             last_message: :redacted,
             state: :redacted,
             log: [],
             reason: reason,
             client_info: false,
             process_label: :undefined
           }},
        meta: %{
          pid: self(),
          time: :logger.timestamp(),
          gl: Process.group_leader(),
          error_logger: %{tag: :error, report_cb: &:gen_server.format_log/1}
        }
      }
    end

    defp rewritten_reason(event) do
      case run_filter(event) do
        %{msg: {:report, %{reason: reason}}} -> reason
        other -> flunk("expected a rewritten report, got #{inspect(other)}")
      end
    end

    @stack [
      {Some.Module, :put, [@topic, @payload], [file: ~c"lib/x.ex", line: 1]},
      {:ets, :insert, 2, [error_info: %{module: :erl_stdlib_errors}]}
    ]

    test "each stack frame has the arity in place of the args" do
      for label <- [{:gen_server, :terminate}, {:gen_statem, :terminate}] do
        assert {:badarg, stack} = rewritten_reason(terminate_event(label, {:badarg, @stack}))

        assert stack == [
                 {Some.Module, :put, 2, [file: ~c"lib/x.ex", line: 1]},
                 {:ets, :insert, 2, [error_info: %{module: :erl_stdlib_errors}]}
               ]
      end
    end

    test "an exception becomes its module" do
      reason = {%KeyError{key: @topic, term: %{@topic => @payload}}, @stack}
      event = terminate_event({:gen_server, :terminate}, reason)
      assert {KeyError, _stack} = rewritten_reason(event)
    end

    test "a reason that is not an atom becomes :redacted" do
      event = terminate_event({:gen_server, :terminate}, {{:bad, @topic}, @stack})
      assert {:redacted, _stack} = rewritten_reason(event)

      event = terminate_event({:gen_server, :terminate}, {:shutdown, @topic})
      out = run_filter(event)
      refute_secrets(inspect(out, limit: :infinity, printable_limit: :infinity))
    end

    test "a proc_lib crash report loses the args and the reason values" do
      event = %{
        level: :error,
        msg:
          {:report,
           %{
             label: {:proc_lib, :crash},
             report: [
               [
                 initial_call: {Some.Module, :init, [:Argument__1]},
                 pid: self(),
                 error_info: {:error, {:bad, @topic}, @stack},
                 dictionary: [secret: @password]
               ],
               []
             ]
           }},
        meta: %{
          pid: self(),
          time: :logger.timestamp(),
          gl: Process.group_leader(),
          domain: [:otp, :sasl],
          error_logger: %{
            tag: :error_report,
            type: :crash_report,
            report_cb: &:proc_lib.report_cb/2
          }
        }
      }

      case run_filter(event) do
        :stop -> :ok
        :ignore -> flunk("the filter must change a proc_lib crash report with values")
        out -> refute_secrets(inspect(out, limit: :infinity, printable_limit: :infinity))
      end
    end
  end

  # --- other events and odd shapes --------------------------------------------------------

  describe "other events" do
    test "a log event from another module is not changed" do
      event = %{
        level: :warning,
        msg: {:string, "hello #{@topic}"},
        meta: %{mfa: {MqttLens.Broker, :log, 3}, pid: self(), time: :logger.timestamp()}
      }

      assert run_filter(event) in [event, :ignore]

      report = %{
        level: :error,
        msg: {:report, %{msg: "x", data: @payload}},
        meta: %{mfa: {:other_lib, :f, 1}, pid: self(), time: :logger.timestamp()}
      }

      assert run_filter(report) in [report, :ignore]
    end

    test "an event of an unknown shape does not make the filter raise" do
      events = [
        %{level: :error, msg: {:report, :not_a_map}, meta: %{mfa: {:emqtt, :f, 1}}},
        %{level: :error, msg: {:string, ["io", ?l | "ist"]}, meta: %{mfa: {:emqtt, :f, 1}}},
        %{level: :error, msg: {~c"~p", [@topic]}, meta: %{mfa: {:emqtt, :f, 1}}},
        %{level: :error, msg: {:report, %{label: {:gen_server, :terminate}}}, meta: %{}},
        %{
          level: :error,
          msg: {:report, %{label: {:gen_server, :terminate}, reason: {:x, :not_a_list}}},
          meta: %{}
        },
        %{
          level: :error,
          msg:
            {:report, %{label: {:gen_server, :terminate}, reason: {:x, [:not_a_frame | :tail]}}},
          meta: %{}
        },
        %{level: :error, msg: {:report, %{label: {:proc_lib, :crash}, report: :odd}}, meta: %{}},
        %{level: :error, msg: :odd, meta: :odd},
        %{level: :error, msg: {:report, %{}}, meta: %{mfa: :odd}}
      ]

      for event <- events do
        result = run_filter(event)
        assert result in [:stop, :ignore] or is_map(result), "bad result for #{inspect(event)}"
      end
    end
  end
end
