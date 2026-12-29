defmodule MqttLens.PublisherEdgesTest do
  @moduledoc """
  The parts of the send connection that the other tests do not reach (ml-orl.7, for the coverage
  gate): a status table with no row, wrong options, a connect that raises, and a library that
  gives an error or an exit at the start of a client.

  Spec: features/publish.md, P3.8, P3.10 and P4.13. The contract is in the moduledoc of
  `MqttLens.PublisherTest`.

  Not async: the process has a registered name.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup

  alias MqttLens.Publisher
  alias MqttLens.Publisher.Client.Emqtt
  alias MqttLens.TestAuditLogEvents, as: LogEvents

  @moduletag :capture_log

  defmodule BadConnect do
    @moduledoc false
    # The first connects fail with an exception, a throw and an exit. Then it is the fake.
    @failures __MODULE__.Failures

    def start(failures), do: Agent.start_link(fn -> failures end, name: @failures)

    def connect(opts) do
      next =
        Agent.get_and_update(@failures, fn
          [next | rest] -> {next, rest}
          [] -> {nil, []}
        end)

      case next do
        :raise -> raise ArgumentError, "marker-connect"
        :throw -> throw("marker-connect")
        :exit -> exit({:timeout, "marker-connect"})
        nil -> MqttLens.FakePublishClient.connect(opts)
      end
    end

    defdelegate publish(client, topic, payload, properties), to: MqttLens.FakePublishClient
  end

  test "a status table with no row is not_connected" do
    # The process makes the table before it writes the first row.
    :ets.new(Publisher, [:named_table, :protected])
    assert Publisher.status() == :not_connected
    :ets.delete(Publisher)
    assert Publisher.status() == :not_connected
  end

  test "publish/4 with options of a wrong type is check_failed, and the client gets no call" do
    start_fake()
    start_publisher()
    await_up(&Publisher.status/0)

    for opts <- [nil, :bad, %{timeout: 10}, 5] do
      assert Publisher.publish(topic(), "on", deadline(), opts) == {:refused, :check_failed}
    end

    assert publish_calls() == []
    assert Publisher.publish(topic(), "on", deadline()) == :sent
  end

  test "a connect that raises, throws or exits is a failed connect with a new attempt" do
    LogEvents.attach()
    on_exit(&LogEvents.detach/0)
    start_fake()
    {:ok, _agent} = BadConnect.start([:raise, :throw, :exit])
    publisher = start_publisher(client: BadConnect)

    {_client, _opts} = await_up(&Publisher.status/0)
    assert Process.whereis(Publisher) == publisher
    for attempt <- 0..2, do: assert_received({:backoff, ^attempt})
    refute_received {:backoff, _attempt}

    for reason <- [:other, :other, :timeout] do
      assert_receive {:log_event, %{meta: %{event: :publish_disconnected}} = event}
      assert event.meta.reason == reason
      refute LogEvents.dump(event) =~ "marker-connect"
    end

    assert Publisher.publish(topic(), "on", deadline()) == :sent
  end

  describe "the adapter of the real library" do
    setup do
      # The client process is linked to the caller.
      Process.flag(:trap_exit, true)
      :ok
    end

    defp opts(extra),
      do: extra ++ [host: ~c"127.0.0.1", port: 1, clientid: "x", proto_ver: :v5]

    test "a client process that does not start gives its error" do
      Process.register(self(), __MODULE__.Taken)

      assert Emqtt.connect(opts(name: __MODULE__.Taken)) ==
               {:error, {:already_started, self()}}
    end

    test "a client process that stops during the connect gives an error, not an exit" do
      # gen_tcp stops the client process for an option that it does not know.
      assert {:error, _reason} = Emqtt.connect(opts(tcp_opts: [:no_such_option]))
    end
  end
end
