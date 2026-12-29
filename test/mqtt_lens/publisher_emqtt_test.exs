defmodule MqttLens.PublisherEmqttTest do
  @moduledoc """
  The send connection with the real MQTT library and a small server on 127.0.0.1 (ml-orl.5).

  Spec: features/publish.md, P3.4 to P3.6 and P3.9 to P3.12, P4.4 and P4.5. The tests look at
  the bytes on the connection, at the options of the open socket and at the compiled code. The
  test with a network that stops is not here (abuse case 16).

  Contract: `MqttLens.Publisher.Client.Emqtt` is the adapter of the behaviour
  `MqttLens.Publisher.Client`. It gives QoS 0 and retain `false` itself. It is the only module of
  the app that calls a send function of emqtt.

  Not async: the process has a registered name.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup

  alias MqttLens.Broker
  alias MqttLens.FakeMqttServer
  alias MqttLens.Publisher
  alias MqttLens.Publisher.Client
  alias MqttLens.Publisher.Client.Emqtt

  @moduletag :capture_log

  defmodule Spy do
    @moduledoc false
    # The real adapter. The test process also gets the client process of each connect.
    @probe __MODULE__.Probe

    def register(pid), do: Process.register(pid, @probe)

    def connect(opts) do
      result = Emqtt.connect(opts)
      send(@probe, {:spy, :connect, result, opts})
      result
    end

    def publish(client, topic, payload, properties) do
      send(@probe, {:spy, :publish, client})
      Emqtt.publish(client, topic, payload, properties)
    end
  end

  setup do
    Spy.register(self())
    :ok
  end

  defp up(mode \\ :option_a, broker \\ %{}, server_opts \\ [], opts \\ []) do
    server = start_supervised!({FakeMqttServer, [test_pid: self()] ++ server_opts})
    address = %{host: "localhost", port: FakeMqttServer.port(server)}

    defaults = [
      client: Spy,
      client_timeout: 2_000,
      publish: publish_config(mode),
      broker: broker_config(mode, Map.merge(address, Map.new(broker)))
    ]

    publisher = start_publisher(Keyword.merge(defaults, opts))
    Map.put(next_up(), :publisher, publisher)
  end

  defp next_up do
    assert_receive {:spy, :connect, {:ok, client}, _opts}, 5_000
    assert_receive {:mqtt_server, :packet, conn, connect}, 2_000
    assert FakeMqttServer.type(connect) == 1
    assert wait_until(fn -> Publisher.status() == :connected end)
    %{client: client, conn: conn, connect: connect}
  end

  defp publish(payload), do: Publisher.publish(topic(), payload, deadline())

  # The MQTT string: 2 bytes with the length, then the text.
  defp string(text), do: <<byte_size(text)::16, text::binary>>

  defp packet(first, body), do: <<first, byte_size(body), body::binary>>

  # The TCP socket of a client, also the one below TLS.
  defp tcp_socket(client) do
    case :emqtt.info(client)[:socket] do
      {:ssl_socket, tcp, _ssl} -> tcp
      tcp when is_port(tcp) -> tcp
    end
  end

  # --- the bytes of a send ----------------------------------------------------------------

  describe "the bytes on the connection" do
    test "MQTT 5: QoS 0, not retained, expiry 5 s, the exact topic and payload" do
      %{conn: conn} = up()

      for payload <- ["on ", "", "{\"é\": 1}\r\n"] do
        assert publish(payload) == :sent
        body = string(topic()) <> <<5, 2, 5::32>> <> payload
        assert_receive {:mqtt_server, :packet, ^conn, bytes}, 2_000
        assert bytes == packet(0x30, body)
      end
    end

    test "MQTT 3.1.1: QoS 0, not retained, no expiry" do
      %{conn: conn} = up(:option_a, [protocol_version: "3.1.1"], version: 4)
      assert publish("on") == :sent
      assert_receive {:mqtt_server, :packet, ^conn, bytes}, 2_000
      assert bytes == packet(0x30, string(topic()) <> "on")
    end

    for {version, level} <- [{"5.0", 5}, {"3.1.1", 4}] do
      test "CONNECT of option A: clean, no Will, no user, no password (#{version})" do
        %{connect: connect} =
          up(:option_a, [protocol_version: unquote(version)], version: unquote(level))

        assert <<0x10, _size, 4::16, "MQTT", unquote(level), flags, _keepalive::16, rest::binary>> =
                 connect

        # Only the bit of clean start. Bits: user, password, Will retain, Will QoS (2), Will.
        assert flags == 0b0000_0010
        assert String.ends_with?(rest, string("lens-send"))
      end
    end
  end

  # --- P3.5: never a subscribe ------------------------------------------------------------

  test "P3.5: the connection never subscribes, and a received message changes nothing" do
    %{conn: conn, publisher: publisher, client: client} = up()
    FakeMqttServer.send_raw(conn, packet(0x30, string("lab/x") <> <<0>> <> "marker-received"))

    for i <- 1..3, do: assert(publish("m#{i}") == :sent)
    assert Process.whereis(Publisher) == publisher
    assert Process.alive?(client)

    types =
      for _ <- 1..3 do
        assert_receive {:mqtt_server, :packet, ^conn, bytes}, 2_000
        FakeMqttServer.type(bytes)
      end

    assert types == [3, 3, 3]
    refute_receive {:mqtt_server, :packet, _conn, _bytes}, 200
  end

  # --- P3.11: the socket ------------------------------------------------------------------

  @socket_options [
    send_timeout: 2_000,
    send_timeout_close: true,
    user_timeout: 5_000,
    linger: {true, 0}
  ]

  describe "P3.11: the open socket has the options" do
    test "with plain TCP" do
      %{client: client} = up()

      assert :inet.getopts(tcp_socket(client), Keyword.keys(@socket_options)) ==
               {:ok, @socket_options}
    end

    @tag :tmp_dir
    test "below TLS, with the user of the send connection", %{tmp_dir: dir} do
      {tls, ca_file} = FakeMqttServer.tls_files!(dir)

      %{client: client, conn: conn, connect: connect} =
        up(:option_b, [ca_file: ca_file], tls: tls)

      assert :inet.getopts(tcp_socket(client), Keyword.keys(@socket_options)) ==
               {:ok, @socket_options}

      [read, send] = passwords()
      assert <<0x10, _size, 4::16, "MQTT", 5, 0b1100_0010, _rest::binary>> = connect
      assert String.ends_with?(connect, string("marker-send-user") <> string(send))
      refute connect =~ read

      assert publish("on") == :sent
      assert_receive {:mqtt_server, :packet, ^conn, bytes}, 2_000
      assert FakeMqttServer.type(bytes) == 3
    end

    @tag :tmp_dir
    test "a server with a different root certificate gets no connection", %{tmp_dir: dir} do
      other = Path.join(dir, "other")
      File.mkdir!(other)
      {tls, _ca_file} = FakeMqttServer.tls_files!(dir)
      {_tls, wrong} = FakeMqttServer.tls_files!(other)
      server = start_supervised!({FakeMqttServer, test_pid: self(), tls: tls})
      address = %{host: "localhost", port: FakeMqttServer.port(server), ca_file: wrong}

      start_publisher(
        client: Spy,
        publish: publish_config(:option_b),
        broker: broker_config(:option_b, address),
        backoff: backoff(60_000)
      )

      assert_receive {:spy, :connect, {:error, _reason}, _opts}, 5_000
      refute_receive {:mqtt_server, :packet, _conn, _bytes}, 200
      assert Publisher.status() == :not_connected
    end
  end

  # --- P3.7, P3.9, P3.10 with the real client ---------------------------------------------

  describe "the real client" do
    test "that hangs is killed: unknown, and the message does not go out later" do
      %{client: client, conn: conn} = up(:option_a, %{}, [], client_timeout: 300)
      ref = Process.monitor(client)
      :erlang.suspend_process(client)

      assert publish("one") == :unknown
      assert_receive {:DOWN, ^ref, :process, ^client, :killed}, 1_000
      assert_receive {:mqtt_server, :closed, ^conn}, 2_000

      %{conn: next} = next_up()
      refute_receive {:mqtt_server, :packet, _conn, _bytes}, 300
      assert publish("two") == :sent
      assert_receive {:mqtt_server, :packet, ^next, bytes}, 2_000
      assert String.ends_with?(bytes, "two")
    end

    test "a connection that the server closes: a new connection, and no message again" do
      %{conn: conn, publisher: publisher} = up()
      assert publish("one") == :sent
      assert_receive {:mqtt_server, :packet, ^conn, _bytes}, 2_000
      FakeMqttServer.close(conn)

      %{conn: next} = next_up()
      assert next != conn
      assert_received {:backoff, 0}
      refute_receive {:mqtt_server, :packet, _conn, _bytes}, 300
      assert Process.whereis(Publisher) == publisher
    end

    test "a server that does not listen: an error, and no exit of the caller" do
      Process.flag(:trap_exit, true)
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)

      opts = [host: ~c"127.0.0.1", port: port, clientid: "x", proto_ver: :v5, clean_start: true]
      assert {:error, _reason} = Emqtt.connect(opts)
    end

    test "connect/1 does not use a reconnect option" do
      server = start_supervised!({FakeMqttServer, test_pid: self()})

      opts = [
        host: ~c"127.0.0.1",
        port: FakeMqttServer.port(server),
        clientid: "x",
        proto_ver: :v5,
        reconnect: true
      ]

      assert {:ok, client} = Emqtt.connect(opts)
      assert :emqtt.info(client)[:reconnect] == 0
      Process.unlink(client)
      Process.exit(client, :kill)
    end
  end

  # --- P3.6 and criterion 4: the code -----------------------------------------------------

  describe "P3.6: the code" do
    test "the behaviour of the send connection has connect/1 and publish/4 only" do
      assert Enum.sort(Client.behaviour_info(:callbacks)) == [connect: 1, publish: 4]

      behaviours = Emqtt.module_info(:attributes) |> Keyword.get_values(:behaviour)
      assert Client in List.flatten(behaviours)
      assert Enum.sort(Emqtt.__info__(:functions)) == [connect: 1, publish: 4]
    end

    test "the client of the read connection has no send function" do
      assert Enum.sort(Broker.Client.behaviour_info(:callbacks)) ==
               [connect: 1, disconnect: 1, subscribe: 2]

      assert Enum.sort(Broker.Client.Emqtt.__info__(:functions)) ==
               [connect: 1, disconnect: 1, subscribe: 2]
    end

    test "only one module calls a send function of emqtt, and it calls no subscribe" do
      calls =
        for {module, imports} <- app_imports(), {:emqtt, name, _arity} <- imports, reduce: %{} do
          acc -> Map.update(acc, module, [name], &[name | &1])
        end

      assert Map.has_key?(calls, Broker.Client.Emqtt), "the test does not see the calls"

      senders = for {module, names} <- calls, Enum.any?(names, &send?/1), do: module
      assert senders == [Emqtt]
      refute Enum.any?(calls[Emqtt], &(Atom.to_string(&1) =~ "subscribe"))
      assert calls |> Map.keys() |> Enum.sort() == [Broker.Client.Emqtt, Emqtt]
    end

    # An `apply/3` with the module emqtt is not in the imports of a module.
    test "no other source file has a name of an emqtt module" do
      files =
        for file <- Path.wildcard("lib/**/*.ex"),
            Enum.any?(atoms(file), &emqtt_module?/1),
            do: file

      assert Enum.sort(files) == [
               "lib/mqtt_lens/broker/client.ex",
               "lib/mqtt_lens/publisher/client.ex"
             ]
    end

    test "/readyz does not look at the send connection (P3.8)" do
      imports = Map.new(app_imports())
      assert Map.has_key?(imports, MqttLensWeb.Plugs.Ops)

      for {module, _name, _arity} <- imports[MqttLensWeb.Plugs.Ops],
          do: assert(module != Publisher)
    end
  end

  defp send?(name), do: Atom.to_string(name) =~ ~r/publish|puback|pubrec|pubrel|pubcomp/

  defp emqtt_module?(atom) do
    name = Atom.to_string(atom)
    name == "emqtt" or String.starts_with?(name, "emqtt_")
  end

  defp atoms(file) do
    {_ast, atoms} =
      file
      |> File.read!()
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        atom, acc when is_atom(atom) -> {atom, [atom | acc]}
        other, acc -> {other, acc}
      end)

    atoms
  end

  # The remote calls of each module that comes from lib/, read from the compiled files.
  defp app_imports do
    ebin = Application.app_dir(:mqtt_lens, "ebin")

    for file <- Path.wildcard(Path.join(ebin, "*.beam")),
        {:ok, {module, [imports: imports, compile_info: info]}} =
          :beam_lib.chunks(String.to_charlist(file), [:imports, :compile_info]),
        not (to_string(info[:source]) =~ "/test/support/"),
        do: {module, imports}
  end
end
