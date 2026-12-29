defmodule MqttLens.PublisherTest do
  @moduledoc """
  Tests of the send connection `MqttLens.Publisher` (ml-orl.5): start, connect options,
  reconnect, refusals and the second check of `allowed_topics`.

  Spec: features/publish.md, P3.1 to P3.8, P3.11, P3.12 and P4.12. The other tests are
  `MqttLens.PublisherUnknownTest` (P3.9, P3.10), `MqttLens.PublisherEmqttTest` (the real MQTT
  library), `MqttLens.PublisherSecretsTest` and `MqttLens.PublisherApplicationTest`.

  Contract under test (the spec does not name these, the tests fix them):

    * `MqttLens.Publisher.publish(topic, payload, deadline, opts \\\\ [])` gives `:sent`,
      `:unknown` or `{:refused, reason}`, with the reason `:not_connected`, `:expired`,
      `:topic_not_allowed` or `:check_failed`. It never raises or exits. `deadline` is a
      monotonic time in ms. The option `:timeout` is the time that the caller waits (6 000 ms).
    * `new_deadline/0` gives the deadline for a confirmation of now: 2 000 ms later.
    * `status/0` gives `:connected` or `:not_connected`. It never waits for the process.
    * `start_link/1` registers the name `MqttLens.Publisher`. Options: `:publish` (the map of
      `MqttLens.Config.Publish`), `:broker` (the map of `MqttLens.Config.Broker`), `:client`
      (default `MqttLens.Publisher.Client.Emqtt`), `:client_timeout` (3 000 ms), `:backoff` (a
      function from the attempt to ms, default `MqttLens.Broker.backoff/1`) and `:stable_ms`
      (60 000 ms, as in the `Broker`).
    * The behaviour `MqttLens.Publisher.Client` has the callbacks `connect/1` and `publish/4`,
      see `MqttLens.FakePublishClient`. The options of `connect/1` use the emqtt names, and the
      socket options are in `:tcp_opts`.
    * The process is a `GenServer`: the tests use `:sys.suspend/1` to make requests wait.

  Not async: the process and the fake client have registered names.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup

  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.FakeMqttClient
  alias MqttLens.FakePublishClient, as: Fake
  alias MqttLens.Publisher

  @moduletag :capture_log

  setup :start_fake

  defp up(opts \\ []) do
    publisher = start_publisher(opts)
    {client, connect_opts} = await_up(&Publisher.status/0)
    %{publisher: publisher, client: client, opts: connect_opts}
  end

  defp publish(topic, payload \\ "on", deadline \\ deadline()),
    do: Publisher.publish(topic, payload, deadline)

  defp connect_opts(mode, broker, publish \\ %{}) do
    up(publish: publish_config(mode, publish), broker: broker_config(mode, broker)).opts
  end

  # --- P3.2: the start --------------------------------------------------------------------

  describe "P3.2: the start" do
    test "the process connects with no send before" do
      up()
      assert publish_calls() == []
    end

    test "the start does not wait for the connect" do
      Fake.push_connects([:wait])
      publisher = start_publisher()

      assert_receive {:fake_publish, :connect_waits, caller}, 2_000
      assert Process.whereis(Publisher) == publisher
      assert Publisher.status() == :not_connected
      Fake.release_connect(caller)
      await_up(&Publisher.status/0)
    end
  end

  # --- a permitted send -------------------------------------------------------------------

  describe "a permitted send" do
    test "gives one call with the exact topic and payload, and the result sent" do
      %{client: client} = up()

      for payload <- ["on", "", " a \r\n\t", "{\"é\": \"☂\"}", String.duplicate("x", 16_384)] do
        assert publish(topic(), payload) == :sent
        assert_received {:fake_publish, :publish, ^client, call}
        assert call.topic == topic()
        assert call.payload == payload
      end

      assert publish_calls() == []
    end

    test "new_deadline/0 is 2 s after now" do
      before = System.monotonic_time(:millisecond)
      deadline = Publisher.new_deadline()
      now = System.monotonic_time(:millisecond)

      assert deadline in (before + 2_000)..(now + 2_000)
    end
  end

  # --- P3.3 to P3.5, P3.7: the connect options --------------------------------------------

  describe "P3.3 to P3.5: the connect options" do
    for {version, proto} <- [{"5.0", :v5}, {"3.1.1", :v4}] do
      @tag proto: proto
      test "host, port and version of [broker], and the own client ID (#{version})", %{proto: v} do
        opts =
          connect_opts(:option_a,
            host: "h.example.org",
            port: 1999,
            protocol_version: unquote(version)
          )

        assert to_string(opts[:host]) == "h.example.org"
        assert opts[:port] == 1999
        assert opts[:proto_ver] == v
        assert opts[:clientid] == "lens-send"
        refute Keyword.has_key?(opts, :hosts)
      end

      test "clean start, no Will and no reconnect of the library (#{version})" do
        opts = connect_opts(:option_a, protocol_version: unquote(version))

        assert opts[:clean_start] == true
        assert Map.get(opts[:properties] || %{}, :"Session-Expiry-Interval", 0) == 0
        assert opts[:reconnect] in [nil, false, 0]

        for key <- Keyword.keys(opts),
            do: refute(String.starts_with?(Atom.to_string(key), "will"), "the option #{key}")
      end
    end

    test "option A: no username key and no password key" do
      opts = connect_opts(:option_a, %{})

      refute Keyword.has_key?(opts, :username)
      refute Keyword.has_key?(opts, :password)
      assert opts[:ssl] in [nil, false]
      refute Keyword.has_key?(opts, :ssl_opts)
    end

    test "option A of a config that also has the read user: no username and no password" do
      read = %{username: "marker-read-user", password: fn -> "marker-read" end}
      opts = connect_opts(:option_a, read)

      refute Keyword.has_key?(opts, :username)
      refute Keyword.has_key?(opts, :password)
    end

    test "option B: the user of the send connection, not of the read connection" do
      opts = connect_opts(:option_b, %{})

      assert opts[:username] == "marker-send-user"
      assert is_function(opts[:password], 0)
      assert opts[:password].() == List.last(passwords())
    end

    @tag :tmp_dir
    test "TLS has the same rules as the read connection", %{tmp_dir: dir} do
      %{cert: der} = :public_key.pkix_test_root_cert(~c"Send Test CA", [])
      path = Path.join(dir, "ca.pem")
      File.write!(path, :public_key.pem_encode([{:Certificate, der, :not_encrypted}]))

      opts = connect_opts(:option_b, ca_file: path)

      assert opts[:ssl] == true
      assert opts[:ssl_opts][:verify] == :verify_peer
      assert opts[:ssl_opts][:server_name_indication] == ~c"broker.example.org"
      assert opts[:ssl_opts][:cacerts] == [der]
      assert Map.new(opts[:ssl_opts]) == Map.new(read_ssl_opts(ca_file: path))
    end

    test "TLS with no ca_file uses the system CA store" do
      opts = connect_opts(:option_b, %{})
      assert opts[:ssl_opts][:verify] == :verify_peer
      assert Map.new(opts[:ssl_opts]) == Map.new(read_ssl_opts(%{}))
    end

    test "a ca_file that is not there: no connect without the check, and the process stays" do
      publisher =
        start_publisher(
          publish: publish_config(:option_b),
          broker: broker_config(:option_b, ca_file: "/nonexistent/ca.pem"),
          backoff: backoff(20)
        )

      assert_receive {:backoff, 0}, 2_000
      assert_receive {:backoff, 1}, 2_000
      refute_received {:fake_publish, :connect, _client, _opts}
      assert Process.whereis(Publisher) == publisher
      assert Publisher.status() == :not_connected
    end
  end

  # The TLS options that the read connection uses for the same [broker] table.
  defp read_ssl_opts(overrides) do
    start_supervised!({FakeMqttClient, test_pid: self()})

    start_supervised!(
      {Broker,
       broker: broker_config(:option_b, overrides),
       limits: Limits.load!(%{"limits" => %{}}),
       store: __MODULE__.NullStore,
       dispatcher: __MODULE__.NullDispatcher,
       client: FakeMqttClient,
       name: __MODULE__.Broker}
    )

    assert_receive {:fake_mqtt, :connect, _client, opts}, 2_000
    Keyword.fetch!(opts, :ssl_opts)
  end

  # --- P3.11: the socket options ----------------------------------------------------------

  describe "P3.11: the socket options" do
    for mode <- [:option_a, :option_b] do
      test "are in the connect options (#{mode})" do
        tcp_opts = connect_opts(unquote(mode), %{})[:tcp_opts]
        assert is_list(tcp_opts), "no :tcp_opts in the connect options"

        # A real socket shows the effect. So the form of the option does not matter.
        {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
        {:ok, port} = :inet.port(listener)
        {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, tcp_opts)

        assert :inet.getopts(socket, [:send_timeout, :send_timeout_close, :user_timeout, :linger]) ==
                 {:ok,
                  send_timeout: 2_000,
                  send_timeout_close: true,
                  user_timeout: 5_000,
                  linger: {true, 0}}
      end
    end
  end

  # --- P3.12: the expiry ------------------------------------------------------------------

  describe "P3.12: the Message Expiry Interval" do
    test "is 5 s with MQTT 5" do
      up(broker: broker_config(:option_a, protocol_version: "5.0"))
      assert publish(topic()) == :sent
      assert_received {:fake_publish, :publish, _client, call}
      assert call.properties == %{"Message-Expiry-Interval": 5}
    end

    test "is not there with MQTT 3.1.1" do
      up(broker: broker_config(:option_a, protocol_version: "3.1.1"))
      assert publish(topic()) == :sent
      assert_received {:fake_publish, :publish, _client, call}
      assert call.properties == %{}
    end
  end

  # --- P3.5: received messages ------------------------------------------------------------

  describe "P3.5: a message that the connection receives" do
    test "is dropped and changes nothing" do
      %{publisher: publisher, client: client} = up()

      message = %{
        qos: 0,
        dup: false,
        retain: false,
        packet_id: :undefined,
        topic: topic(),
        properties: %{},
        payload: "marker-received",
        via: :default,
        client_pid: client
      }

      for received <- [{:publish, message}, {:puback, %{}}, {:connected, %{}}, :unknown, {:a, 1}],
          do: Fake.deliver(client, received)

      assert publish(topic(), "after") == :sent
      assert [%{payload: "after"}] = publish_calls()
      assert Process.info(publisher, :message_queue_len) == {:message_queue_len, 0}

      state = inspect(:sys.get_state(publisher), limit: :infinity, printable_limit: :infinity)
      refute state =~ "marker-received"
      refute_received {:backoff, _attempt}
      assert Process.whereis(Publisher) == publisher
    end
  end

  # --- P3.7: the reconnect ----------------------------------------------------------------

  describe "P3.7: the reconnect" do
    test "each connect that fails gives one retry, with the next attempt" do
      Fake.push_connects([{:error, :econnrefused}, {:error, :nxdomain}, {:error, :closed}])
      publisher = start_publisher(backoff: backoff(20))
      await_up(&Publisher.status/0)

      for attempt <- 0..2, do: assert_received({:backoff, ^attempt})
      refute_receive {:backoff, _attempt}, 200
      for _failed <- 0..2, do: assert_received({:fake_publish, :connect, nil, _opts})
      refute_received {:fake_publish, :connect, _client, _opts}
      assert Process.whereis(Publisher) == publisher
    end

    for {name, reason} <- [
          tcp_closed: {:shutdown, :tcp_closed},
          killed: :killed,
          normal: :normal,
          frame: {:shutdown, {:frame_parse_error, :invalid}}
        ] do
      @tag reason: reason
      test "a client that stops (#{name}) gives one new connection", %{reason: reason} do
        %{publisher: publisher, client: client} = up()
        Fake.exit_client(client, reason)

        {next, _opts} = await_next(client)
        assert next != client
        assert_received {:backoff, 0}
        refute_receive {:backoff, _attempt}, 200
        assert Process.whereis(Publisher) == publisher
      end
    end

    test "a DISCONNECT of the broker, with its message and its exit, gives one new connection" do
      %{client: client} = up()
      Fake.server_disconnect(client, 0x8E)

      await_next(client)
      assert_received {:backoff, 0}
      refute_receive {:backoff, _attempt}, 200
      refute_received {:fake_publish, :connect, _client, _opts}
    end

    test "a connection that fails soon does not set the attempt back" do
      Enum.reduce(0..3, up().client, fn attempt, client ->
        Fake.exit_client(client, {:shutdown, :tcp_closed})
        assert_receive {:backoff, ^attempt}, 2_000
        {next, _opts} = await_next(client)
        next
      end)
    end

    test "a connection that stays up sets the attempt back, only for its own time" do
      %{client: first} = up(stable_ms: 2_000)
      Fake.exit_client(first, {:shutdown, :tcp_closed})
      assert_receive {:backoff, 0}, 2_000
      {second, _opts} = await_next(first)

      Process.sleep(1_000)
      Fake.exit_client(second, {:shutdown, :tcp_closed})
      assert_receive {:backoff, 1}, 2_000
      {third, _opts} = await_next(second)

      # The timer of the second connection would end now. The third is up for 1.4 s.
      Process.sleep(1_400)
      Fake.exit_client(third, {:shutdown, :tcp_closed})
      assert_receive {:backoff, 2}, 2_000
      {fourth, _opts} = await_next(third)

      Process.sleep(2_300)
      Fake.exit_client(fourth, {:shutdown, :tcp_closed})
      assert_receive {:backoff, 0}, 2_000
    end

    test "by default the delay comes from Broker.backoff/1 and the stable time is 60 s" do
      session = :trace.session_create(:publisher_test, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)
      {:module, Broker} = Code.ensure_loaded(Broker)

      for mfa <- [
            {Broker, :backoff, 1},
            {:erlang, :send_after, 3},
            {:erlang, :send_after, 4},
            {:erlang, :start_timer, 3},
            {:erlang, :start_timer, 4}
          ],
          do: 1 = :trace.function(session, mfa, true, [:global])

      :trace.process(session, :new_processes, true, [:call])
      Fake.push_connects([{:error, :econnrefused}])
      start_publisher(backoff: :default)
      await_up(&Publisher.status/0)

      assert_receive {:trace, _pid, :call, {Broker, :backoff, [0]}}, 2_000
      assert_receive {:trace, _pid, :call, {:erlang, _timer, [60_000 | _]}}, 2_000
    end
  end

  defp await_next(client) do
    {next, opts} = await_up(&Publisher.status/0)
    assert next != client
    {next, opts}
  end

  # --- P3.8: not connected ----------------------------------------------------------------

  describe "P3.8: a send with no connection is refused at once" do
    test "no process" do
      assert Publisher.status() == :not_connected
      assert publish(topic()) == {:refused, :not_connected}
    end

    test "while the first connect waits, also when it succeeds later" do
      Fake.push_connects([:wait])
      start_publisher()
      assert_receive {:fake_publish, :connect_waits, caller}, 2_000

      {time, result} = :timer.tc(fn -> publish(topic()) end, :millisecond)
      Fake.release_connect(caller)

      assert result == {:refused, :not_connected}
      assert time < 1_000, "the refusal needed #{time} ms"
      await_up(&Publisher.status/0)
      assert publish_calls() == []
    end

    test "after a connect that failed" do
      Fake.push_connects([{:error, :econnrefused}])
      start_publisher(backoff: backoff(60_000))
      assert_receive {:backoff, 0}, 2_000

      assert publish(topic()) == {:refused, :not_connected}
      assert publish_calls() == []
    end

    test "after a lost connection, and the message does not go out after the reconnect" do
      %{client: client} = up(backoff: backoff(500))
      Fake.exit_client(client, {:shutdown, :tcp_closed})
      assert wait_until(fn -> Publisher.status() == :not_connected end)

      assert publish(topic(), "lost") == {:refused, :not_connected}
      await_next(client)
      assert publish_calls() == []
      assert publish(topic(), "next") == :sent
      assert [%{payload: "next"}] = publish_calls()
    end

    test "status/0 does not wait for the process" do
      %{publisher: publisher} = up()
      :sys.suspend(publisher)
      {time, status} = :timer.tc(fn -> Publisher.status() end, :millisecond)
      :sys.resume(publisher)

      assert status == :connected
      assert time < 1_000
    end

    test "the status goes away with the process" do
      up()
      stop_supervised!(Publisher)
      assert Publisher.status() == :not_connected
      assert publish(topic()) == {:refused, :not_connected}
    end
  end

  # --- P4.12: the second check of allowed_topics ------------------------------------------

  describe "P4.12: the process checks allowed_topics" do
    test "a topic that is not in the list is refused, and the client gets no call" do
      up(publish: publish_config(:option_a, allowed_topics: ["lab/test/a/set", "lab/+/on"]))

      for topic <- [
            "lab/test/b/set",
            "lab/test/a/set/x",
            "lab/test/a",
            "lab/test/a/set/",
            "Lab/test/a/set",
            "lab/x/y/on",
            "lab/+/on",
            "lab/#",
            "#",
            "$SYS/on",
            "",
            <<"lab/", 0xFF, "/on">>
          ] do
        assert {topic, publish(topic)} == {topic, {:refused, :topic_not_allowed}}
      end

      assert publish_calls() == []
      assert publish("lab/x/on") == :sent
    end

    test "the process has its own copy of the list" do
      up()
      old = Application.fetch_env(:mqtt_lens, :publish)

      on_exit(fn ->
        case old do
          {:ok, value} -> Application.put_env(:mqtt_lens, :publish, value)
          :error -> Application.delete_env(:mqtt_lens, :publish)
        end
      end)

      Application.put_env(
        :mqtt_lens,
        :publish,
        publish_config(:option_a, allowed_topics: ["lab/other"])
      )

      assert publish("lab/other") == {:refused, :topic_not_allowed}
      assert publish(topic()) == :sent
      assert [%{topic: "lab/test/a/set"}] = publish_calls()
    end
  end

  # --- P4.13: values that no check can use ------------------------------------------------

  describe "a value that no check can use" do
    test "a deadline that is not an integer is no deadline without an end" do
      %{publisher: publisher} = up()

      # In the term order an integer is less than each of these values.
      for deadline <- [nil, :infinity, "2000", {:a, 1}, 1.0e300],
          do: assert(publish(topic(), "on", deadline) == {:refused, :check_failed})

      assert publish_calls() == []
      assert Process.whereis(Publisher) == publisher
    end

    test "a topic or a payload that is not a binary is refused" do
      %{publisher: publisher} = up()

      for payload <- [nil, :on, 1, ["on"], %{}],
          do: assert(publish(topic(), payload) == {:refused, :check_failed})

      for topic <- [nil, :topic, 1, ~c"lab/test/a/set"] do
        assert {:refused, reason} = publish(topic)
        assert reason in [:check_failed, :topic_not_allowed]
      end

      assert publish_calls() == []
      assert Process.whereis(Publisher) == publisher
    end
  end

  # --- P3.1: a failure of the process -----------------------------------------------------

  describe "the end of the process" do
    test "a stop also ends a client that hangs" do
      %{client: client} = up()
      ref = Process.monitor(client)
      Fake.hang(client)

      stop_supervised!(Publisher)
      assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 1_000
    end
  end
end

defmodule MqttLens.PublisherTest.NullStore do
  @moduledoc false
  def put(_msg), do: {:dropped, :test}
end

defmodule MqttLens.PublisherTest.NullDispatcher do
  @moduledoc false
  def push(_topic, _seq), do: :ok
end
