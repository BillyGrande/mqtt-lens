defmodule MqttLens.CrashReasonTest do
  @moduledoc """
  Tests of the reason in `format_status/1` of `Store`, `Dispatcher` and `Broker` (ml-226,
  criterion 4, T17).

  Contract, for a reason `{class, list}`:

    * The class stays visible: an atom, or the module of an exception. Any other class becomes
      `:redacted`.
    * An item of the list stays only if it is a stack frame `{module, function, arity,
      location}` with a safe location: only a `:file` with a charlist and a `:line` with an
      integer. If the frame has the arguments, their number replaces them.
    * Each other item becomes `:redacted`.
    * `format_status/1` never raises. If it raises, `gen_server` uses the status with no
      change, so the crash report has the topic and the payload.

  Out of scope: a location with an `:error_info` that has only a `:module`, and a frame of an
  anonymous function (`{fun, arity, location}`).

  Spec: architecture/supervision-tree.md ("Crash reports (T17)").
  """
  use ExUnit.Case, async: true

  @modules [MqttLens.Store, MqttLens.Dispatcher, MqttLens.Broker]

  @topic "kt226/hidden/SECRET-TOPIC"
  @payload "kp226-SECRET-PAYLOAD"
  @loc [file: ~c"lib/some_file.ex", line: 7]
  @frame {:gen_server, :try_handle_call, 4, [file: ~c"gen_server.erl", line: 2470]}

  # The reason after format_status/1. The result must not have the topic or the payload.
  defp format(module, reason) do
    status = %{state: nil, message: nil, reason: reason, log: []}
    assert %{reason: result} = module.format_status(status)

    text = inspect(result, limit: :infinity, printable_limit: :infinity)
    refute text =~ "SECRET", "a secret is in the reason: #{text}"
    result
  end

  # Items that are not a stack frame.
  defp not_frames do
    [
      @topic,
      String.to_charlist(@topic),
      {@topic, 1},
      {:a, @payload},
      %{payload: @payload},
      [@topic, @payload],
      {{@topic, 1}, %{payload: @payload}},
      {:topic, @topic, 1},
      # The size of a frame, but not a frame.
      {@topic, :put, 1, @loc},
      {:put, @topic, 1, @loc},
      {:put, :topic, @topic, @loc},
      {:put, :topic, %{payload: @payload}, @loc},
      {:put, :topic, 1.5, @loc},
      {:put, :topic, [@topic | @payload], @loc},
      {:put, :topic, 1, @loc, @payload}
    ]
  end

  defp unsafe_locations do
    [
      @topic,
      %{file: @topic},
      {:file, @topic},
      [@topic],
      [file: @topic],
      [file: [@topic]],
      [file: ~c"lib/some_file.ex", line: @payload],
      [file: ~c"lib/some_file.ex", line: 7, topic: @topic],
      [{:file, ~c"lib/some_file.ex"}, {:line, 7}, {@topic, 1}],
      [{:file, ~c"lib/some_file.ex"} | @topic],
      [error_info: %{cause: {3, :binary, :type, @payload}, module: :erl_erts_errors}]
    ]
  end

  for module <- @modules do
    describe "criterion 4: #{inspect(module)}.format_status/1" do
      @describetag target: module

      test "an item that is not a stack frame becomes :redacted", %{target: module} do
        for item <- not_frames() do
          assert format(module, {:badmatch, [item]}) == {:badmatch, [:redacted]},
                 "not redacted: #{inspect(item)}"
        end
      end

      test "a frame with a location that is not safe becomes :redacted", %{target: module} do
        for location <- unsafe_locations(), args <- [1, [@topic]] do
          assert format(module, {:badarg, [{:m, :f, args, location}]}) == {:badarg, [:redacted]},
                 "not redacted: #{inspect(location)}"
        end
      end

      test "each item is changed alone, and the order stays", %{target: module} do
        reason = {:shutdown, [@topic, @frame, {:a, @payload}, {:m, :f, [@topic, 1], @loc}]}

        assert format(module, reason) ==
                 {:shutdown, [:redacted, @frame, :redacted, {:m, :f, 2, @loc}]}
      end

      test "the reasons of today stay the same", %{target: module} do
        stack = [{:m, :f, [@topic, %{payload: @payload}], @loc}, @frame, {:m, :g, 0, []}]
        safe = [{:m, :f, 2, @loc}, @frame, {:m, :g, 0, []}]
        exception = %FunctionClauseError{module: :m, function: :f, arity: 1, args: [@topic]}

        assert format(module, {:badarg, stack}) == {:badarg, safe}
        assert format(module, {exception, stack}) == {FunctionClauseError, safe}
        assert format(module, {{:badmatch, @topic}, stack}) == {:redacted, safe}
        assert format(module, {:badarg, []}) == {:badarg, []}
        assert format(module, :normal) == :normal
        assert format(module, :unexpected_call) == :unexpected_call
        assert format(module, @topic) == :redacted
        assert format(module, {:shutdown, @topic}) == :redacted
      end

      test "a list with a tail that is not a list does not raise", %{target: module} do
        for list <- [[@topic | @payload], [@frame | {:a, @payload}], [@frame, @topic | :tail]] do
          assert {:badmatch, _} = format(module, {:badmatch, list})
        end
      end
    end
  end
end
