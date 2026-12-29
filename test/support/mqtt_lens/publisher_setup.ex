defmodule MqttLens.PublisherSetup do
  @moduledoc """
  Shared helpers of the tests of `MqttLens.Publisher` (ml-orl.5). The contract of the module is
  in the moduledoc of `MqttLens.PublisherTest`.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias MqttLens.FakePublishClient

  @topic "lab/test/a/set"
  @read_password "marker-read-password-51c0"
  @send_password "marker-send-password-8d3e"

  @doc "A topic that `allowed_topics` permits."
  def topic, do: @topic

  @doc "The passwords of the read and of the send connection."
  def passwords, do: [@read_password, @send_password]

  @doc "The map of `MqttLens.Config.Publish.load!/2` with sending on."
  def publish_config(mode, overrides \\ %{}) do
    option_b? = mode == :option_b

    Map.merge(
      %{
        enabled: true,
        anonymous: not option_b?,
        username: if(option_b?, do: "marker-send-user"),
        password: if(option_b?, do: fn -> @send_password end),
        client_id: "lens-send",
        allowed_topics: if(option_b?, do: ["lab/test/+/set"], else: [@topic]),
        send_window_minutes: 15,
        require_fresh_login: false,
        max_payload_bytes: 4096,
        user_events_per_minute: 20,
        total_sends_per_minute: 30
      },
      Map.new(overrides)
    )
  end

  @doc "The map of `MqttLens.Config.Broker.load!/2`. Option B has TLS and a read user."
  def broker_config(mode, overrides \\ %{}) do
    option_b? = mode == :option_b

    Map.merge(
      %{
        host: "broker.example.org",
        port: if(option_b?, do: 8883, else: 1883),
        tls: option_b?,
        ca_file: nil,
        anonymous: not option_b?,
        username: if(option_b?, do: "marker-read-user"),
        password: if(option_b?, do: fn -> @read_password end),
        protocol_version: "5.0",
        client_id: "lens-read",
        subscribe_roots: ["#"]
      },
      Map.new(overrides)
    )
  end

  @doc "Start the control process of the fake client for the calling test."
  def start_fake(_context \\ %{}) do
    start_supervised!({FakePublishClient, test_pid: self()})
    :ok
  end

  @doc """
  Start `MqttLens.Publisher` with the fake client. The value `:default` removes an option. The
  default `:backoff` of the tests gives 0 ms and tells the test process the attempt.
  """
  def start_publisher(opts \\ [], restart \\ :temporary) do
    args =
      [
        publish: publish_config(:option_a),
        broker: broker_config(:option_a),
        client: FakePublishClient,
        client_timeout: 200,
        backoff: backoff(0)
      ]
      |> Keyword.merge(opts)
      |> Enum.reject(fn {_key, value} -> value == :default end)

    start_supervised!({MqttLens.Publisher, args}, restart: restart)
  end

  @doc "A `:backoff` function that gives `ms` and sends `{:backoff, attempt}` to the test."
  def backoff(ms) do
    test = self()

    fn attempt ->
      send(test, {:backoff, attempt})
      ms
    end
  end

  @doc "Wait for the next connect that succeeds. `status` is `&Publisher.status/0`."
  def await_up(status) do
    assert_receive {:fake_publish, :connect, client, opts} when is_pid(client), 3_000
    assert wait_until(fn -> status.() == :connected end), "the status is not :connected"
    {client, opts}
  end

  @doc "A deadline `ms` from now, as `Publisher.new_deadline/0` gives it for 2 s."
  def deadline(ms \\ 2_000), do: System.monotonic_time(:millisecond) + ms

  @doc "Wait until `fun` gives true, for at most `timeout` ms."
  def wait_until(fun, timeout \\ 3_000) do
    cond do
      fun.() ->
        true

      timeout <= 0 ->
        false

      true ->
        Process.sleep(10)
        wait_until(fun, timeout - 10)
    end
  end

  @doc "Wait until the mailbox of a suspended process has a message."
  def await_queued(pid) do
    assert wait_until(fn -> Process.info(pid, :message_queue_len) != {:message_queue_len, 0} end)
  end

  @doc "All calls of `publish/4` of the fake client until now and in the next `ms`."
  def publish_calls(ms \\ 200) do
    receive do
      {:fake_publish, :publish, _client, call} -> [call | publish_calls(ms)]
    after
      ms -> []
    end
  end
end
