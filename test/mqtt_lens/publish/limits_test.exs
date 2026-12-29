defmodule MqttLens.Publish.LimitsTest do
  @moduledoc """
  The limits of sending (ml-orl.7).

  Spec: features/publish.md, P5.2 to P5.4 and P5.6; threat-model.md, T25 and abuse cases 13 and
  18.

  Contract under test (the spec does not name these, the tests fix them):

    * `MqttLens.Publish.Limits` is one process with this registered name. `start_link/1` takes
      `:user_events_per_minute` and `:total_sends_per_minute` (the values of `[publish]`),
      `:clock` (a 0-arity function, monotonic ms, can be negative) and `:sweep_interval_ms`
      (60 000 ms).
    * `take_user(sub)` counts one event of a user, `take_total()` one send of the full app. They
      give `:ok`, `:limited` or `:no_answer`. They never raise or exit. `take_user/2` and
      `take_total/1` also take the time in ms that the caller waits.
    * A bucket has 10 tokens when it is full, for each rate. A token comes back in
      60 000 / rate ms, with no rounding error. An event that is limited takes no token.
    * A bucket that is full again is removed at the next sweep. A bucket that is not full stays.

  Not async: the process has a registered name.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  import MqttLens.PublisherSetup, only: [wait_until: 1]

  alias MqttLens.Publish.Limits

  @moduletag :capture_log

  @t0 -7_000_000_000

  defp start(opts \\ []) do
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @t0)

    defaults = [
      user_events_per_minute: 20,
      total_sends_per_minute: 30,
      clock: fn -> :atomics.get(clock, 1) end
    ]

    pid = start_supervised!({Limits, Keyword.merge(defaults, opts)})
    %{pid: pid, clock: clock}
  end

  defp set(%{clock: clock}, ms), do: :atomics.put(clock, 1, @t0 + ms)

  defp take(:user), do: Limits.take_user("user-1")
  defp take(:total), do: Limits.take_total()

  # The number of events that pass before the first one that is limited.
  defp passed(kind, count \\ 0) do
    case take(kind) do
      :ok when count < 1_000 -> passed(kind, count + 1)
      :limited -> count
    end
  end

  for {kind, key} <- [user: :user_events_per_minute, total: :total_sends_per_minute] do
    describe "the bucket of the #{kind}" do
      @describetag kind: kind, key: key

      test "has a burst of 10 for each rate", %{kind: kind, key: key} do
        for rate <- [1, 2, 20, 30, 120, 600] do
          start([{key, rate}])
          assert passed(kind) == 10, "rate #{rate}"
          stop_supervised!(Limits)
        end
      end

      test "gets one token in 60 s / rate, not earlier", %{kind: kind, key: key} do
        for {rate, ms} <- [{20, 3_000}, {30, 2_000}, {120, 500}, {1, 60_000}] do
          world = start([{key, rate}])
          assert passed(kind) == 10
          set(world, ms - 1)
          assert take(kind) == :limited, "rate #{rate}"
          set(world, ms)
          assert passed(kind) == 1, "rate #{rate}"
          stop_supervised!(Limits)
        end
      end

      test "an event that is limited takes no token", %{kind: kind, key: key} do
        world = start([{key, 20}])
        assert passed(kind) == 10

        for ms <- 1..2_999//100 do
          set(world, ms)
          assert take(kind) == :limited
        end

        set(world, 3_000)
        assert take(kind) == :ok
      end

      test "never has more than 10 tokens", %{kind: kind, key: key} do
        world = start([{key, 120}])
        assert passed(kind) == 10
        set(world, 24 * 3_600_000)
        assert passed(kind) == 10
      end

      # P5.6: MqttLens.RateLimit would give the full burst after 5 minutes.
      test "stays until it is full, also after more than 5 minutes", %{kind: kind, key: key} do
        world = start([{key, 1}, {:sweep_interval_ms, 5}])
        assert passed(kind) == 10
        set(world, 5 * 60_000 + 30_000)
        Process.sleep(100)
        assert passed(kind) == 5
        set(world, 9 * 60_000)
        Process.sleep(100)
        assert passed(kind) == 4
      end

      test "is full after a restart of the process", %{kind: kind, key: key} do
        start([{key, 1}])
        assert passed(kind) == 10
        stop_supervised!(Limits)
        start([{key, 1}])
        assert passed(kind) == 10
      end

      # Abuse case 18. The clock stands still, so each event more than 10 is above the limit.
      test "events at the same time do not go above the limit", %{kind: kind} do
        start()

        results =
          1..300
          |> Enum.map(fn _ -> Task.async(fn -> take(kind) end) end)
          |> Task.await_many(10_000)

        assert Enum.frequencies(results) == %{ok: 10, limited: 290}
      end

      # The model uses integers: 60 000 units are one token.
      property "agrees with an exact model", %{kind: kind, key: key} do
        check all(
                rate <- integer(1..120),
                steps <- list_of(integer(0..9_000), min_length: 1, max_length: 60),
                max_runs: 40
              ) do
          world = start([{key, rate}])
          full = 10 * 60_000

          Enum.reduce(steps, {0, full}, fn step, {now, units} ->
            units = min(full, units + step * rate)
            set(world, now + step)
            expected = if units >= 60_000, do: :ok, else: :limited
            assert take(kind) == expected
            {now + step, if(expected == :ok, do: units - 60_000, else: units)}
          end)

          stop_supervised!(Limits)
        end
      end
    end
  end

  test "each user has a bucket, and the bucket of the app is a different one" do
    start()
    assert passed(:user) == 10
    assert Limits.take_user("user-2") == :ok
    assert Limits.take_user("USER-1") == :ok
    assert passed(:total) == 10
    assert Limits.take_user("user-2") == :ok
    assert take(:user) == :limited
  end

  test "the default clock is the clock of the VM" do
    start_supervised!({Limits, user_events_per_minute: 120, total_sends_per_minute: 1})
    for _ <- 1..10, do: assert(take(:user) == :ok)
    assert wait_until(fn -> take(:user) == :ok end)
    assert take(:total) == :ok
  end

  describe "a sweep" do
    # The words of the state and of the tables of the process.
    defp words(pid) do
      tables = for table <- :ets.all(), :ets.info(table, :owner) == pid, do: table
      sizes = Enum.map(tables, &:ets.info(&1, :memory))
      :erts_debug.flat_size(:sys.get_state(pid)) + Enum.sum(sizes)
    end

    test "removes the full buckets and keeps each other one" do
      %{pid: pid} = world = start(user_events_per_minute: 2, sweep_interval_ms: 10)
      Limits.take_user("first")
      empty = words(pid)

      for i <- 1..3_000, do: assert(Limits.take_user("sub-#{i}") == :ok)
      assert words(pid) > empty + 9_000

      set(world, 20_000)
      assert passed(:user) == 10
      # Each bucket with one event is full after 30 s. The one of user-1 needs 5 minutes.
      set(world, 60_000)
      assert wait_until(fn -> words(pid) < empty + 5_000 end)
      assert passed(:user) == 1
    end
  end

  describe "P5.4: with no answer of the process" do
    test "a process that does not run gives no_answer" do
      assert take(:user) == :no_answer
      assert take(:total) == :no_answer
    end

    test "a process that hangs gives no_answer after the time of the caller" do
      %{pid: pid} = start()
      :sys.suspend(pid)

      for fun <- [fn -> Limits.take_user("user-1", 100) end, fn -> Limits.take_total(100) end] do
        {time, result} = :timer.tc(fun, :millisecond)
        assert result == :no_answer
        assert time in 90..1_000
      end

      :sys.resume(pid)
      # No late answer comes to the caller.
      _ = :sys.get_state(pid)
      assert Process.info(self(), :messages) == {:messages, []}
    end

    test "a process that stops during the call gives no_answer" do
      %{pid: pid} = start()
      :sys.suspend(pid)
      task = Task.async(fn -> take(:total) end)

      assert wait_until(fn ->
               Process.info(pid, :message_queue_len) != {:message_queue_len, 0}
             end)

      Process.exit(pid, :kill)
      assert Task.await(task) == :no_answer
    end
  end

  test "a message that is not for the process changes nothing" do
    %{pid: pid} = start()
    assert passed(:user) == 10
    send(pid, :other)
    assert take(:user) == :limited
    assert Process.whereis(Limits) == pid
  end
end
