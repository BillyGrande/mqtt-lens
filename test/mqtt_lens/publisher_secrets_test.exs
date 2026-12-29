defmodule MqttLens.PublisherSecretsTest do
  @moduledoc """
  No log line, crash report or status of the send connection has a password, a topic or a
  payload (ml-orl.5, criterion 4; T17; threat-model.md, abuse case 14).

  Spec: features/publish.md, section 3; architecture/observability.md (`publish_connected` and
  `publish_disconnected`: as `broker_connected` and `broker_disconnected`, with only a reduced
  reason). The event name is in the metadata key `:event`, the reason atom in `:reason`.

  The contract is in the moduledoc of `MqttLens.PublisherTest`. The log level is debug, so the
  tests also see the lines of the MQTT library.

  Not async: the process has a registered name, and the tests change the log level.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import MqttLens.PublisherSetup

  alias MqttLens.FakeMqttServer
  alias MqttLens.FakePublishClient, as: Fake
  alias MqttLens.Publisher
  alias MqttLens.TestAuditLogEvents, as: LogEvents

  @payload "marker-payload-7f21"

  setup do
    start_fake()
    level = Logger.level()
    Logger.configure(level: :debug)
    LogEvents.attach()

    on_exit(fn ->
      LogEvents.detach()
      Logger.configure(level: level)
    end)
  end

  defp up(opts \\ []) do
    publisher =
      start_publisher(
        [publish: publish_config(:option_b), broker: broker_config(:option_b)] ++ opts
      )

    {client, _opts} = await_up(&Publisher.status/0)
    %{publisher: publisher, client: client}
  end

  defp publish, do: Publisher.publish(topic(), @payload, deadline())

  defp events(ms \\ 200) do
    receive do
      {:log_event, event} -> [event | events(ms)]
    after
      ms -> []
    end
  end

  defp secrets, do: [@payload, topic(), "marker-send-user", "marker-read-user" | passwords()]

  defp assert_clean(text) do
    for secret <- secrets() do
      refute String.contains?(text, secret), "found #{secret} in #{String.slice(text, 0, 2_000)}"
    end
  end

  # Runs `fun`, then checks the text of the log and all parts of each event.
  defp clean_events(fun) do
    {events, log} =
      with_log(fn ->
        fun.()
        events()
      end)

    assert_clean(log)
    for event <- events, do: event |> LogEvents.dump() |> assert_clean()
    events
  end

  defp named(events, name), do: Enum.filter(events, &(&1.meta[:event] == name))

  test "a connection and a send: publish_connected, and no secret" do
    events =
      clean_events(fn ->
        %{publisher: publisher} = up()
        assert publish() == :sent
        assert publish() == :sent

        status = :sys.get_status(publisher)
        assert_clean(inspect(status, limit: :infinity, printable_limit: :infinity))
        state = :sys.get_state(publisher)

        for password <- passwords() do
          refute inspect(state, limit: :infinity, printable_limit: :infinity) =~ password
        end
      end)

    assert [%{level: :info}] = named(events, :publish_connected)
  end

  test "a refusal has no secret" do
    clean_events(fn ->
      up()
      assert Publisher.publish("marker/other", @payload, deadline()) != :sent
      assert Publisher.publish(topic(), @payload, deadline(-1)) != :sent
    end)
    |> Enum.each(fn event -> refute LogEvents.dump(event) =~ "marker/other" end)
  end

  for {name, answer} <- [
        {"an error", {:error, {:closed, @payload}}},
        {"an exit", {:exit, {{:badmatch, @payload}, [{:emqtt, :shoot, [@payload], []}]}}},
        {"an exit of the parser", {:exit, {:shutdown, {:frame_parse_error, @payload}}}},
        {"a raise", {:raise, %RuntimeError{message: @payload}}},
        {"a throw", {:throw, @payload}},
        {"no answer", :hang}
      ] do
    @tag answer: answer
    test "#{name} of the client during a send has no secret in the log", %{answer: answer} do
      events =
        clean_events(fn ->
          up()
          Fake.set_answer(answer)
          assert publish() == :unknown
        end)

      for event <- named(events, :publish_disconnected) do
        assert is_atom(event.meta[:reason]) and event.meta[:reason] != nil
      end
    end
  end

  test "a lost connection: publish_disconnected with a reason atom" do
    events =
      clean_events(fn ->
        %{client: client} = up()
        Fake.exit_client(client, {:shutdown, {:frame_parse_error, @payload}})
        {next, _opts} = await_up(&Publisher.status/0)
        Fake.server_disconnect(next, 0x87, %{"Reason-String": @payload})
        await_up(&Publisher.status/0)
      end)

    assert [first, second] = named(events, :publish_disconnected)

    for event <- [first, second] do
      assert event.level == :warning
      assert is_atom(event.meta[:reason]) and event.meta[:reason] != nil
    end

    assert second.meta[:reason] == :not_authorized
  end

  test "a connect that fails: publish_disconnected with a reason atom" do
    Fake.push_connects([{:error, {:tls_alert, {:bad_certificate, @payload}}}])
    events = clean_events(fn -> up() end)

    assert [%{level: :warning, meta: %{reason: :tls_error}}] =
             named(events, :publish_disconnected)
  end

  describe "a crash of the send process" do
    test "with the request in its hand" do
      events =
        clean_events(fn ->
          %{publisher: publisher} = up()
          ref = Process.monitor(publisher)
          # No code of the process can use this state.
          :sys.replace_state(publisher, fn _state -> :marker_state end)
          assert publish() in [:unknown, {:refused, :check_failed}, {:refused, :not_connected}]

          if Process.whereis(Publisher) == publisher, do: Process.exit(publisher, :kill)
          assert_receive {:DOWN, ^ref, :process, ^publisher, _reason}, 2_000
          assert publish_calls() == []
        end)

      assert events != []
    end

    test "with a reason that has the request" do
      events =
        clean_events(fn ->
          %{publisher: publisher} = up()
          assert publish() == :sent
          :sys.terminate(publisher, {:marker, topic(), @payload, passwords()})
        end)

      assert Enum.any?(events, &(LogEvents.text(&1) =~ "terminat"))
    end

    test "after a request that it does not know" do
      clean_events(fn ->
        %{publisher: publisher} = up()
        ref = Process.monitor(publisher)
        GenServer.cast(publisher, {:marker, @payload, topic()})
        send(publisher, {:"$gen_call", {self(), make_ref()}, {:marker, @payload, topic()}})

        # It can stop, as the Broker does, or continue.
        receive do
          {:DOWN, ^ref, :process, ^publisher, reason} ->
            assert_clean(inspect(reason, limit: :infinity, printable_limit: :infinity))
        after
          500 -> assert Process.whereis(Publisher) == publisher
        end
      end)
    end

    test "by a kill during a send" do
      clean_events(fn ->
        %{publisher: publisher} = up(client_timeout: 5_000)
        Fake.set_answer(:hang)
        test = self()
        spawn_link(fn -> send(test, {:result, publish()}) end)
        assert_receive {:fake_publish, :publish, _client, _call}, 1_000
        Process.exit(publisher, :kill)
        assert_receive {:result, :unknown}, 2_000
      end)
    end
  end

  @tag :tmp_dir
  test "the lines of the real MQTT library have no secret", %{tmp_dir: dir} do
    {tls, ca_file} = FakeMqttServer.tls_files!(dir)
    server = start_supervised!({FakeMqttServer, test_pid: self(), tls: tls})
    address = %{host: "localhost", port: FakeMqttServer.port(server), ca_file: ca_file}

    events =
      clean_events(fn ->
        start_publisher(
          client: :default,
          publish: publish_config(:option_b),
          broker: broker_config(:option_b, address)
        )

        assert_receive {:mqtt_server, :packet, conn, _connect}, 5_000
        assert wait_until(fn -> Publisher.status() == :connected end)
        assert publish() == :sent
        assert_receive {:mqtt_server, :packet, ^conn, publish}, 2_000
        assert String.ends_with?(publish, @payload)
        # The same bytes back to the client.
        FakeMqttServer.send_raw(conn, publish)
        FakeMqttServer.close(conn)
        assert_receive {:mqtt_server, :packet, _next, _connect}, 5_000
      end)

    assert Enum.any?(events, &match?(%{meta: %{mfa: {:emqtt, _, _}}}, &1))
  end
end
