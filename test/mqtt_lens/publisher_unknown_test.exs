defmodule MqttLens.PublisherUnknownTest do
  @moduledoc """
  The time limits and the result `unknown` of the send connection (ml-orl.5, criteria 2 and 3).

  Spec: features/publish.md, P3.9, P3.10 and P3.13; threat-model.md, abuse cases 10, 14 and 15.
  After the call of the MQTT client starts, each result that is not `:ok` is `:unknown`. The
  client gets no second call, also not after the reconnect. A client that hangs is killed.

  The contract is in the moduledoc of `MqttLens.PublisherTest`. What the client does here is
  what `emqtt:publish_via/3` can do (see `MqttLens.FakePublishClient`).

  Not async: the process and the fake client have registered names.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup

  alias MqttLens.FakePublishClient, as: Fake
  alias MqttLens.Publisher

  @moduletag :capture_log

  setup :start_fake

  defp up(opts \\ [], restart \\ :temporary) do
    publisher = start_publisher(opts, restart)
    {client, _opts} = await_up(&Publisher.status/0)
    %{publisher: publisher, client: client}
  end

  # A caller in its own process. The result comes as {:result, value}.
  defp caller(payload, deadline \\ deadline(), opts \\ []) do
    test = self()

    spawn_link(fn ->
      send(test, {:result, Publisher.publish(topic(), payload, deadline, opts)})
    end)
  end

  # --- P3.10: the client gives an answer that is not :ok, or it stops ---------------------

  describe "P3.10: after the call starts, the result is unknown and there is no second call" do
    for {name, answer} <- [
          {"the error closed", {:error, :closed}},
          {"the error of the send timeout", {:error, :timeout}},
          {"the error not_connected", {:error, :not_connected}},
          {"the error expired", {:error, :expired}},
          {"an answer that is not :ok", {:answer, {:ok, %{reason_code: 0}}}},
          {"the answer nil", {:answer, nil}},
          {"the answer refused", {:answer, {:refused, :not_connected}}},
          {"an exit shutdown", {:exit, {:shutdown, :tcp_closed}}},
          {"an exit normal", {:exit, :normal}},
          {"an exit noproc", {:exit, :noproc}},
          {"an exit timeout", {:exit, {:timeout, {:gen_statem, :call, []}}}},
          {"an exit of a crash", {:exit, {:badarg, [{:emqtt, :shoot, 2, []}]}}},
          {"a kill", {:exit, :killed}},
          {"a raise", {:raise, %ArgumentError{message: "marker"}}},
          {"a throw", {:throw, :marker}}
        ] do
      @tag answer: answer
      test "#{name}", %{answer: answer} do
        %{publisher: publisher} = up()
        Fake.set_answer(answer)

        assert Publisher.publish(topic(), "one", deadline()) == :unknown
        Fake.set_answer(:ok)
        assert [%{payload: "one"}] = publish_calls(300)

        # The process continues, and the next message goes out one time.
        assert Process.whereis(Publisher) == publisher
        assert wait_until(fn -> Publisher.status() == :connected end)
        assert Publisher.publish(topic(), "two", deadline()) == :sent
        assert [%{payload: "two"}] = publish_calls()
      end
    end

    test "a client that is not alive when the call starts" do
      %{publisher: publisher, client: client} = up()
      ref = Process.monitor(client)
      :sys.suspend(publisher)
      caller("dead")
      await_queued(publisher)
      Process.exit(client, :kill)
      assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 1_000
      :sys.resume(publisher)

      assert_receive {:result, result}, 2_000

      case publish_calls(300) do
        [_call] -> assert result == :unknown
        [] -> assert result == {:refused, :not_connected}
      end
    end
  end

  # --- P3.9: the client gives no answer ---------------------------------------------------

  describe "P3.9: a client that does not answer" do
    test "is killed after the limit, not asked to stop, and the result is unknown" do
      %{publisher: publisher, client: client} = up(client_timeout: 300)
      ref = Process.monitor(client)
      Fake.set_answer(:hang)

      {time, result} =
        :timer.tc(fn -> Publisher.publish(topic(), "one", deadline()) end, :millisecond)

      Fake.set_answer(:ok)
      assert result == :unknown
      assert time in 300..2_000
      assert_receive {:DOWN, ^ref, :process, ^client, :killed}, 1_000

      # One new connection, and nothing goes out again.
      {next, _opts} = await_up(&Publisher.status/0)
      assert next != client
      assert_received {:backoff, 0}
      refute_received {:backoff, _attempt}
      assert [%{payload: "one"}] = publish_calls(300)
      assert Process.whereis(Publisher) == publisher
      assert Publisher.publish(topic(), "two", deadline()) == :sent
    end

    test "an answer before the limit is sent" do
      %{client: client} = up(client_timeout: 2_000)
      Fake.set_answer({:delay, 300})
      assert Publisher.publish(topic(), "slow", deadline()) == :sent
      assert Process.alive?(client)
      refute_received {:backoff, _attempt}
    end

    test "the limit is 3 s by default" do
      %{client: client} = up(client_timeout: :default)
      ref = Process.monitor(client)
      Fake.set_answer(:hang)

      {time, result} =
        :timer.tc(fn -> Publisher.publish(topic(), "one", deadline()) end, :millisecond)

      Fake.set_answer(:ok)
      assert result == :unknown
      assert time in 2_900..5_000
      assert_receive {:DOWN, ^ref, :process, ^client, :killed}, 1_000
    end
  end

  # --- P3.9: the deadline -----------------------------------------------------------------

  describe "P3.9: the deadline" do
    test "a send after the deadline is refused, and the client gets no call" do
      up()
      assert Publisher.publish(topic(), "late", deadline(-1)) == {:refused, :expired}
      assert publish_calls() == []
    end

    test "a request that waits in the process until its deadline is over is refused" do
      %{publisher: publisher} = up()
      :sys.suspend(publisher)
      caller("late", deadline(100))
      await_queued(publisher)
      Process.sleep(200)
      :sys.resume(publisher)

      assert_receive {:result, {:refused, :expired}}, 2_000
      assert publish_calls() == []
      assert Publisher.publish(topic(), "next", deadline()) == :sent
    end

    test "no two sends at the same time, and the second is not sent after a lost connection" do
      up(client_timeout: 500, backoff: backoff(60_000))
      Fake.set_answer(:hang)
      caller("one")
      assert_receive {:fake_publish, :publish, _client, %{payload: "one"}}, 1_000

      second = Task.async(fn -> Publisher.publish(topic(), "two", deadline()) end)
      assert_receive {:result, :unknown}, 2_000
      assert Task.await(second) in [{:refused, :not_connected}, {:refused, :expired}]
      assert publish_calls() == []
    end

    test "many callers: one call at a time" do
      up(client_timeout: 2_000)
      Fake.set_answer({:delay, 50})
      for i <- 1..5, do: caller("m#{i}")
      results = for _ <- 1..5, do: assert_receive({:result, _}, 3_000)

      calls = publish_calls()
      assert length(calls) == Enum.count(results, &(&1 == {:result, :sent}))
      assert calls != []

      calls
      |> Enum.map(& &1.at)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.each(fn [first, second] -> assert second - first >= 49 end)
    end
  end

  # --- P3.9 and P3.10: the process gives no answer or stops -------------------------------

  describe "P3.10: the send process gives no answer or stops" do
    test "no answer: the result is unknown, and no late answer comes to the caller" do
      %{publisher: publisher} = up()
      :sys.suspend(publisher)
      result = Publisher.publish(topic(), "one", deadline(50), timeout: 150)
      Process.sleep(50)
      :sys.resume(publisher)
      _ = :sys.get_state(publisher)

      assert result == :unknown
      assert publish_calls() == []
      assert Process.info(self(), :messages) == {:messages, []}
    end

    test "the caller waits for 6 s by default" do
      %{publisher: publisher} = up()
      :sys.suspend(publisher)

      {time, result} =
        :timer.tc(fn -> Publisher.publish(topic(), "one", deadline()) end, :millisecond)

      :sys.resume(publisher)
      assert result == :unknown
      assert time in 5_900..8_000
      assert publish_calls() == []
    end

    # OTP gives the caller the reason of the stop. A stop with the reason :noproc has the same
    # shape as a call to a name that is not registered.
    for reason <- [:noproc, :normal, :shutdown, :timeout, {:shutdown, :noproc}] do
      @tag reason: reason
      test "a stop with the reason #{inspect(reason)} after the request", %{reason: reason} do
        %{publisher: publisher} = up()
        :sys.suspend(publisher)
        caller("one")
        await_queued(publisher)
        :sys.terminate(publisher, reason)

        assert_receive {:result, :unknown}, 2_000
        assert publish_calls() == []
      end
    end

    test "a kill during a send: unknown, and nothing goes out after the restart" do
      %{publisher: publisher, client: client} = up([client_timeout: 5_000], :permanent)
      Fake.set_answer(:hang)
      caller("one")
      assert_receive {:fake_publish, :publish, ^client, %{payload: "one"}}, 1_000
      Process.exit(publisher, :kill)

      assert_receive {:result, :unknown}, 2_000
      Fake.set_answer(:ok)
      {next, _opts} = await_up(&Publisher.status/0)
      assert next != client
      assert publish_calls(300) == []
      assert Publisher.publish(topic(), "two", deadline()) == :sent
    end

    test "a stop by the supervisor during a send" do
      %{client: client} = up(client_timeout: 500)
      ref = Process.monitor(client)
      Fake.set_answer(:hang)
      caller("one")
      assert_receive {:fake_publish, :publish, ^client, _call}, 1_000

      stop_supervised!(Publisher)
      assert_receive {:result, :unknown}, 2_000
      assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 1_000
      assert publish_calls() == []
    end
  end
end
