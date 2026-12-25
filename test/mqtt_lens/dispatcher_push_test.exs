defmodule MqttLens.DispatcherPushTest do
  @moduledoc """
  Tests of the arguments of `Dispatcher.push/2` and of the `:name` option of
  `Dispatcher.start_link/1` (ml-226, criteria 5 and 6).

  Contract:

    * `push/2` raises in the caller when `seq` is not a positive integer. It sends nothing. The
      text of the exception has no topic (T17).
    * `push/2` must reach each Dispatcher that is started. `start_link/1` with a name either
      refuses the name (it raises or returns an error, and no process stays), or the
      Dispatcher has this name and `push/2` reaches it. A name that has no effect is not
      permitted: the caller does not see the fault.
    * The name `MqttLens.Dispatcher` stays permitted.

  Spec: architecture/supervision-tree.md ("Dispatcher").

  The tests are not async: the Dispatcher has a registered name.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Dispatcher

  @pubsub MqttLens.DispatcherPushTest.PubSub
  @secret "push226/SECRET-TOPIC"

  # --- criterion 5 ------------------------------------------------------------

  defp result_of_push(topic, seq) do
    Dispatcher.push(topic, seq)
  rescue
    error -> {:raised, error}
  end

  describe "criterion 5: push/2 checks seq in the caller" do
    # The test process has the name, so it gets each cast.
    setup do
      Process.register(self(), Dispatcher)
      :ok
    end

    for seq <- [0, -1, 1.0, "1", nil, :infinity, [1], {1}] do
      test "seq #{inspect(seq)} raises, and nothing is sent" do
        result = result_of_push(@secret, unquote(Macro.escape(seq)))

        refute_received {:"$gen_cast", _}
        assert {:raised, error} = result
        refute Exception.message(error) =~ "SECRET"
      end
    end

    test "a positive integer is sent, also a large one" do
      for seq <- [1, 2, 1_000_000_000_000_000_000_000] do
        assert Dispatcher.push("push/ok", seq) == :ok
        assert_received {:"$gen_cast", {:push, "push/ok", ^seq}}
      end
    end

    test "a topic that is not a binary raises as before" do
      for topic <- [nil, :topic, ~c"topic", 1] do
        assert {:raised, _} = result_of_push(topic, 1)
      end

      refute_received {:"$gen_cast", _}
    end
  end

  # --- criterion 6 ------------------------------------------------------------

  # {:ok, pid}, or :refused when start_link/1 raises or returns an error.
  defp start(opts) do
    Process.flag(:trap_exit, true)

    try do
      Dispatcher.start_link([pubsub: @pubsub, batch_interval_ms: 20] ++ opts)
    rescue
      _ -> :refused
    catch
      :exit, _ -> :refused
    else
      {:ok, pid} ->
        on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
        {:ok, pid}

      _error ->
        :refused
    end
  end

  defp assert_push_arrives do
    :ok = Dispatcher.push("push/named", 7)
    assert_receive {:mqtt_lens, :batch, [{"push/named", 7}]}, 1_000
  end

  describe "criterion 6: the name of start_link/1" do
    setup do
      start_supervised!({Phoenix.PubSub, name: @pubsub})
      :ok = Dispatcher.subscribe(@pubsub)
    end

    test "with no name, push/2 reaches the Dispatcher" do
      assert {:ok, pid} = start([])
      assert Process.whereis(Dispatcher) == pid
      assert_push_arrives()
    end

    test "with the name MqttLens.Dispatcher, push/2 reaches the Dispatcher" do
      assert {:ok, pid} = start(name: Dispatcher)
      assert Process.whereis(Dispatcher) == pid
      assert_push_arrives()
    end

    for name <- [__MODULE__.Other, {:global, __MODULE__.Other}] do
      test "the name #{inspect(name)} is refused, or push/2 reaches the Dispatcher" do
        name = unquote(Macro.escape(name))

        case start(name: name) do
          {:ok, pid} ->
            assert GenServer.whereis(name) == pid
            assert_push_arrives()

          :refused ->
            assert GenServer.whereis(name) == nil
            assert Process.whereis(Dispatcher) == nil
        end
      end
    end

    # GenServer starts a process with no name for `name: nil`.
    test "the name nil is refused, or push/2 reaches the Dispatcher" do
      case start(name: nil) do
        {:ok, _pid} -> assert_push_arrives()
        :refused -> assert Process.whereis(Dispatcher) == nil
      end
    end
  end
end
