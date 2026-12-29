defmodule MqttLens.PublisherApplicationTest do
  @moduledoc """
  The send connection in the application (ml-orl.5): it starts only with `enabled: true`, and a
  failure of it does not stop the app.

  Spec: features/publish.md, P3.1 and P3.2. This is a test build: a release stops at the start
  with `enabled: true` (P2.7, `MqttLens.ConfigPublishStopTest`).

  Contract: the application gives `MqttLens.Publisher` the maps `:publish` and `:broker` of the
  app env, with the real MQTT client. It does not start it when `:start_publisher` of the app env
  is `false`, as `:start_broker` does for the `Broker`. The default is `true`. `config/test.exs`
  sets `false`, so that no other test connects to the host of an example. This value can only
  switch the process off.

  Not async: the tests stop and start the application.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup

  alias MqttLens.FakeMqttServer
  alias MqttLens.Publisher
  alias MqttLens.TestApp

  @moduletag :capture_log

  setup do
    server = start_supervised!({FakeMqttServer, test_pid: self()})
    %{address: %{host: "127.0.0.1", port: FakeMqttServer.port(server)}}
  end

  defp start_app(publish, address, env \\ []) do
    env =
      Keyword.merge(
        [
          publish: publish,
          broker: broker_config(:option_a, address),
          start_broker: false,
          start_publisher: true
        ],
        env
      )

    old = TestApp.restart_app(env)
    on_exit(fn -> TestApp.restore_app(old) end)
  end

  defp assert_no_send_process do
    refute_receive {:mqtt_server, :packet, _conn, _bytes}, 300
    assert Process.whereis(Publisher) == nil
    assert Publisher.status() == :not_connected
    assert Publisher.publish(topic(), "on", deadline()) == {:refused, :not_connected}

    for pid <- Process.list(), {:dictionary, dict} <- [Process.info(pid, :dictionary)] do
      refute match?({Publisher, _, _}, dict[:"$initial_call"])
    end
  end

  defp ancestors(pid) do
    {:dictionary, dict} = Process.info(pid, :dictionary)

    for ancestor <- dict[:"$ancestors"],
        do: if(is_atom(ancestor), do: Process.whereis(ancestor), else: ancestor)
  end

  test "enabled: true starts one connection with the start of the app, and it can send", %{
    address: address
  } do
    start_app(publish_config(:option_a), address)

    assert_receive {:mqtt_server, :packet, conn, connect}, 3_000
    assert FakeMqttServer.type(connect) == 1
    assert String.ends_with?(connect, "lens-send")
    assert wait_until(fn -> Publisher.status() == :connected end)
    assert Publisher.publish(topic(), "on", Publisher.new_deadline()) == :sent
    assert_receive {:mqtt_server, :packet, ^conn, bytes}, 2_000
    assert FakeMqttServer.type(bytes) == 3
    refute_receive {:mqtt_server, :packet, _conn, _bytes}, 200
  end

  test "enabled: false starts no process of sending", %{address: address} do
    start_app(publish_config(:option_a, enabled: false), address)
    assert_no_send_process()
  end

  test "no value in the app env starts no process of sending", %{address: address} do
    start_app(nil, address)
    assert_no_send_process()
  end

  test "start_publisher: false starts no process of sending", %{address: address} do
    start_app(publish_config(:option_a), address, start_publisher: false)
    assert_no_send_process()
  end

  test "the process has its own supervisor, not the one of the ingest", %{address: address} do
    start_app(publish_config(:option_a), address)
    publisher = Process.whereis(Publisher)
    assert is_pid(publisher)
    [supervisor, parent | _rest] = ancestors(publisher)

    assert parent == Process.whereis(MqttLens.Supervisor)
    refute supervisor == Process.whereis(MqttLens.IngestSupervisor)

    children = Supervisor.which_children(supervisor)
    assert Enum.any?(children, &match?({_id, ^publisher, :worker, _modules}, &1))
    refute Enum.any?(children, fn {id, _pid, _type, _modules} -> id == MqttLens.Store end)
  end

  test "a process that fails one time starts again", %{address: address} do
    start_app(publish_config(:option_a), address)
    publisher = Process.whereis(Publisher)
    assert is_pid(publisher)
    assert_receive {:mqtt_server, :packet, first, _connect}, 3_000
    Process.exit(publisher, :kill)

    assert_receive {:mqtt_server, :packet, second, connect}, 3_000
    assert second != first
    assert FakeMqttServer.type(connect) == 1
    assert Process.whereis(Publisher) not in [nil, publisher]
  end

  test "a process that fails again and again does not stop the ingest or the app", %{
    address: address
  } do
    start_app(publish_config(:option_a), address)
    names = [MqttLens.Supervisor, MqttLens.IngestSupervisor, MqttLens.Store, MqttLensWeb.Endpoint]
    before = Enum.map(names, &Process.whereis/1)
    assert Enum.all?(before, &is_pid/1)

    # More failures than 3 restarts of 3 supervisors in 5 s.
    kills = kill_again(40, System.monotonic_time(:millisecond) + 3_000)
    assert kills > 0
    Process.sleep(200)

    assert Enum.map(names, &Process.whereis/1) == before
    assert List.keymember?(Application.started_applications(), :mqtt_lens, 0)
  end

  defp kill_again(0, _end_at), do: 0

  defp kill_again(count, end_at) do
    pid = Process.whereis(Publisher)

    cond do
      System.monotonic_time(:millisecond) > end_at ->
        0

      pid == nil ->
        Process.sleep(10)
        kill_again(count, end_at)

      true ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
        1 + kill_again(count - 1, end_at)
    end
  end
end
