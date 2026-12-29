defmodule MqttLens.PublishApplicationTest do
  @moduledoc """
  The limits and the audit writer in the application (ml-orl.7).

  Spec: features/publish.md, P2.2, P5.2 to P5.4 and P6.6. This is a test build: a release stops
  at the start with `enabled: true` (P2.7).

  Contract: with `enabled: true` in the app env `:publish` the application starts
  `MqttLens.Publish.Limits` (with the two rates of this map) and `MqttLens.Audit` before the send
  connection and the endpoint, thus they stop after them. `:start_publisher` has no effect on
  them. Else none of them runs. A failure of them, also again and again, does not stop the app or
  the send connection: sends are then refused.

  A test that sends writes two audit lines to the standard output of the test run.

  Not async: the tests stop and start the application.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup
  import MqttLens.PublishSetup, only: [confirm: 2, draft: 0, page: 0]

  alias MqttLens.Audit
  alias MqttLens.FakeMqttServer
  alias MqttLens.Publish.Limits
  alias MqttLens.Publisher
  alias MqttLens.TestApp

  @moduletag :capture_log

  @kept [MqttLens.Supervisor, MqttLens.IngestSupervisor, MqttLens.Store, MqttLensWeb.Endpoint]

  defp start_app(publish, env \\ []) do
    env = Keyword.merge([publish: publish, broker: broker_config(:option_a)], env)
    old = TestApp.restart_app([start_broker: false, start_publisher: false] ++ env)
    on_exit(fn -> TestApp.restore_app(old) end)
  end

  defp start_app_with_connection(changes \\ []) do
    server = start_supervised!({FakeMqttServer, test_pid: self()})
    address = %{host: "127.0.0.1", port: FakeMqttServer.port(server)}
    broker = broker_config(:option_a, address)
    env = [broker: broker, start_publisher: true]
    config = publish_config(:option_a, changes)
    old = TestApp.restart_app([publish: config, start_broker: false] ++ env)
    on_exit(fn -> TestApp.restore_app(old) end)
    assert_receive {:mqtt_server, :packet, _conn, _connect}, 3_000
    assert wait_until(fn -> Publisher.status() == :connected end)
  end

  # The PUBLISH packets that the server got.
  defp sent_packets do
    receive do
      {:mqtt_server, :packet, _conn, bytes} ->
        if FakeMqttServer.type(bytes) == 3, do: [bytes | sent_packets()], else: sent_packets()
    after
      300 -> []
    end
  end

  # The child of MqttLens.Supervisor that is the process or has it below it.
  defp top_child(pid) do
    {:dictionary, dict} = Process.info(pid, :dictionary)

    pids =
      for ancestor <- [pid | dict[:"$ancestors"]],
          do: if(is_atom(ancestor), do: Process.whereis(ancestor), else: ancestor)

    index = Enum.find_index(pids, &(&1 == Process.whereis(MqttLens.Supervisor)))
    Enum.at(pids, index - 1)
  end

  defp start_position(pid) do
    child = top_child(pid)

    # The last child that started is the first one of the list.
    MqttLens.Supervisor
    |> Supervisor.which_children()
    |> Enum.reverse()
    |> Enum.find_index(fn {_id, pid, _type, _modules} -> pid == child end)
  end

  test "enabled: true starts the two processes, before the connection and the endpoint" do
    start_app_with_connection()
    limits = Process.whereis(Limits)
    audit = Process.whereis(Audit)
    assert is_pid(limits) and is_pid(audit)

    for pid <- [limits, audit], later <- [Publisher, MqttLensWeb.Endpoint] do
      assert start_position(pid) < start_position(Process.whereis(later))
    end
  end

  test "a send goes through the app one time, and a refusal does not" do
    start_app_with_connection()
    page = page()
    assert confirm(page, draft()) == :sent
    assert confirm(page, %{draft() | topic: "lab/other"}) == {:refused, :not_permitted}
    assert [bytes] = sent_packets()
    assert String.ends_with?(bytes, "on")
  end

  test "the limits have the rates of the configuration" do
    start_app(publish_config(:option_a, user_events_per_minute: 120, total_sends_per_minute: 1))
    for _ <- 1..10, do: assert(Limits.take_user("user-1") == :ok)
    for _ <- 1..10, do: assert(Limits.take_total() == :ok)
    assert Limits.take_total() == :limited

    # One token in 0.5 s. With the default rate it needs 3 s.
    Process.sleep(700)
    assert Limits.take_user("user-1") == :ok
    assert Limits.take_total() == :limited
  end

  test "start_publisher: false starts the two processes, and a send is not_connected" do
    start_app(publish_config(:option_a))
    assert is_pid(Process.whereis(Limits))
    assert is_pid(Process.whereis(Audit))
    assert Process.whereis(Publisher) == nil
    assert confirm(page(), draft()) == {:refused, :not_connected}
  end

  for {name, publish} <- [
        {"no value", nil},
        {"enabled: false", quote(do: publish_config(:option_a, enabled: false))},
        {"a value that is not true", quote(do: publish_config(:option_a, enabled: "true"))}
      ] do
    test "#{name} in the app env starts none of them" do
      start_app(unquote(publish))
      assert is_pid(Process.whereis(MqttLensWeb.Endpoint))
      assert Process.whereis(Limits) == nil
      assert Process.whereis(Audit) == nil
    end
  end

  for module <- [Limits, Audit] do
    @tag process: module
    test "#{inspect(module)}: one failure gives a restart", %{process: module} do
      start_app(publish_config(:option_a))
      pid = Process.whereis(module)
      kept = Enum.map(@kept, &Process.whereis/1)
      Process.exit(pid, :kill)
      assert wait_until(fn -> Process.whereis(module) not in [nil, pid] end)
      assert Enum.map(@kept, &Process.whereis/1) == kept
    end

    @tag process: module
    test "#{inspect(module)}: many failures do not stop the app, and a send is refused or sent",
         %{process: module} do
      start_app_with_connection()
      kept = Enum.map([Publisher | @kept], &Process.whereis/1)
      assert Enum.all?(kept, &is_pid/1)

      # More failures than 3 restarts of 3 supervisors in 5 s.
      assert kill_again(module, 40, System.monotonic_time(:millisecond) + 3_000) > 0
      Process.sleep(200)

      assert Enum.map([Publisher | @kept], &Process.whereis/1) == kept
      assert List.keymember?(Application.started_applications(), :mqtt_lens, 0)

      result = confirm(page(), draft())
      packets = sent_packets()

      if Process.whereis(module) do
        assert {result, length(packets)} == {:sent, 1}
      else
        # The two processes can have one supervisor or one for each.
        assert {:refused, reason} = result
        assert reason in [:check_failed, :audit_failed]
        assert packets == []
      end
    end
  end

  defp kill_again(_module, 0, _end_at), do: 0

  defp kill_again(module, count, end_at) do
    pid = Process.whereis(module)

    cond do
      System.monotonic_time(:millisecond) > end_at ->
        0

      pid == nil ->
        Process.sleep(10)
        kill_again(module, count, end_at)

      true ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
        1 + kill_again(module, count - 1, end_at)
    end
  end
end
