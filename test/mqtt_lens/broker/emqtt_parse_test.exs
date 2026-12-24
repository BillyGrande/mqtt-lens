defmodule MqttLens.Broker.EmqttParseTest do
  # Contract of the MQTT 5 parser that the app loads (emqtt_frame of emqtt, ml-y05.35.3.1).
  #   1 The parse of the user properties of a packet takes linear time. A packet of
  #     max_packet_bytes with only user properties parses in less than @time_limit_ms.
  #   2 The parsed value has the user properties in the order of the packet, also with equal
  #     keys and between other properties. No user property: no 'User-Property' key.
  # The tests of part 2 are true for each correct parser. They must stay true.
  #
  # Two checks for part 1, because time alone depends on the machine:
  #   - work: the reductions (the work counter of the VM) for two sizes. It does not depend on
  #     the speed or the load of the machine.
  #   - time: a fixed limit, about 100 times more than a linear parse needs.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias MqttLens.Config.Limits

  require Record

  @hrl "emqtt/include/emqtt.hrl"
  Record.defrecordp(:mqtt_packet, Record.extract(:mqtt_packet, from_lib: @hrl))
  Record.defrecordp(:mqtt_packet_header, Record.extract(:mqtt_packet_header, from_lib: @hrl))
  Record.defrecordp(:mqtt_packet_connect, Record.extract(:mqtt_packet_connect, from_lib: @hrl))
  Record.defrecordp(:mqtt_packet_connack, Record.extract(:mqtt_packet_connack, from_lib: @hrl))
  Record.defrecordp(:mqtt_packet_publish, Record.extract(:mqtt_packet_publish, from_lib: @hrl))

  @connect 1
  @connack 2
  @time_limit_ms 1_000

  # The size of the bigger packet of the work check, as a multiple of the smaller one.
  # Linear work gives a factor near 32. Quadratic work gives a factor of more than 200.
  @size_factor 32
  @work_factor_limit 2 * @size_factor

  defp max_packet_bytes, do: Limits.load!(%{}).max_packet_bytes

  # --- Encoder of the test (it does not use emqtt) ---

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, rem(n, 128)::7, varint(div(n, 128))::binary>>

  defp utf8(text), do: <<byte_size(text)::16, text::binary>>

  defp prop({:user, key, value}), do: <<0x26, utf8(key)::binary, utf8(value)::binary>>
  defp prop({:"Payload-Format-Indicator", v}), do: <<0x01, v>>
  defp prop({:"Message-Expiry-Interval", v}), do: <<0x02, v::32>>
  defp prop({:"Content-Type", v}), do: <<0x03, utf8(v)::binary>>
  defp prop({:"Response-Topic", v}), do: <<0x08, utf8(v)::binary>>
  defp prop({:"Correlation-Data", v}), do: <<0x09, utf8(v)::binary>>
  defp prop({:"Subscription-Identifier", v}), do: <<0x0B, varint(v)::binary>>
  defp prop({:"Topic-Alias", v}), do: <<0x23, v::16>>

  defp publish(props, payload \\ "x") do
    encoded = for p <- props, into: <<>>, do: prop(p)
    frame(<<utf8("a/b")::binary, varint(byte_size(encoded))::binary, encoded::binary>>, payload)
  end

  defp frame(variable, payload) do
    body = variable <> payload
    <<0x30, varint(byte_size(body))::binary, body::binary>>
  end

  # A PUBLISH of `bytes` bytes (or a few bytes fewer) with only empty user properties
  # (5 bytes each, the smallest size, so the highest count).
  defp full_packet(bytes) do
    count = div(bytes - 16, 5)
    packet = publish(List.duplicate({:user, "", ""}, count), "")
    size = byte_size(packet)
    assert size <= bytes and size > bytes - 16
    {packet, count}
  end

  # --- Parser ---

  defp state do
    :emqtt_frame.initial_parse_state(%{version: 5, max_size: max_packet_bytes()})
  end

  defp parse!(bin) do
    assert {:ok, packet, "", _state} = :emqtt_frame.parse(bin, state())
    packet
  end

  defp publish_props(bin) do
    mqtt_packet(variable: variable) = parse!(bin)
    mqtt_packet_publish(variable, :properties)
  end

  # Parse in a new process. Returns {reductions, milliseconds, number of user properties}.
  defp measure(bin) do
    state = state()

    task =
      Task.async(fn ->
        {:reductions, r0} = Process.info(self(), :reductions)
        t0 = System.monotonic_time(:microsecond)
        {:ok, packet, "", _} = :emqtt_frame.parse(bin, state)
        t1 = System.monotonic_time(:microsecond)
        {:reductions, r1} = Process.info(self(), :reductions)
        mqtt_packet(variable: variable) = packet
        props = mqtt_packet_publish(variable, :properties)
        {r1 - r0, (t1 - t0) / 1000, length(props[:"User-Property"])}
      end)

    Task.await(task, 120_000)
  end

  # The value that the parser must give for a list of properties.
  defp expected(props) do
    user = for {:user, k, v} <- props, do: {k, v}
    ids = for {:"Subscription-Identifier", v} <- props, do: v
    other = for {k, v} <- props, k != :"Subscription-Identifier", into: %{}, do: {k, v}

    other
    |> put_unless_empty(:"User-Property", user)
    |> put_unless_empty(:"Subscription-Identifier", ids)
    |> one_id()
  end

  defp put_unless_empty(map, _key, []), do: map
  defp put_unless_empty(map, key, list), do: Map.put(map, key, list)

  # One subscription identifier is an integer. Two or more are a list.
  defp one_id(%{"Subscription-Identifier": [id]} = map),
    do: %{map | "Subscription-Identifier": id}

  defp one_id(map), do: map

  describe "user properties parse in linear time" do
    test "the tested module is the one of the emqtt dependency" do
      {:module, :emqtt_frame} = Code.ensure_loaded(:emqtt_frame)
      path = to_string(:code.which(:emqtt_frame))
      assert path == Application.app_dir(:emqtt, "ebin/emqtt_frame.beam")
    end

    @tag timeout: 180_000
    test "#{@size_factor} times more user properties need about #{@size_factor} times more work" do
      big = max_packet_bytes()
      {small_packet, small_count} = full_packet(div(big, @size_factor))
      {big_packet, big_count} = full_packet(big)
      assert big_count >= @size_factor * small_count

      {small_work, _, ^small_count} = measure(small_packet)
      {big_work, _, ^big_count} = measure(big_packet)

      factor = big_work / small_work

      assert factor < @work_factor_limit,
             "#{small_count} user properties: #{small_work} reductions, " <>
               "#{big_count}: #{big_work} reductions (factor #{Float.round(factor, 1)}, " <>
               "limit #{@work_factor_limit}). The parse time is not linear."
    end

    @tag timeout: 180_000
    test "a packet of max_packet_bytes with only user properties parses in the time limit" do
      {packet, count} = full_packet(max_packet_bytes())

      # The best of 3 runs: a short stop of the machine is not a failure.
      best =
        Enum.reduce_while(1..3, :infinity, fn _, best ->
          {_, ms, ^count} = measure(packet)
          best = min(ms, best)
          if best < @time_limit_ms, do: {:halt, best}, else: {:cont, best}
        end)

      assert best < @time_limit_ms,
             "#{count} user properties (#{byte_size(packet)} bytes): #{round(best)} ms, " <>
               "limit #{@time_limit_ms} ms"
    end
  end

  describe "the parsed properties" do
    test "no property gives an empty map" do
      assert publish_props(publish([])) == %{}
    end

    test "other properties and no user property: no User-Property key" do
      props = [{:"Content-Type", "text/plain"}, {:"Topic-Alias", 7}]

      assert publish_props(publish(props)) == %{
               "Content-Type": "text/plain",
               "Topic-Alias": 7
             }
    end

    test "one user property gives a list with one pair" do
      assert publish_props(publish([{:user, "k", "v"}])) == %{"User-Property": [{"k", "v"}]}
    end

    test "user properties keep the order of the packet" do
      props = for i <- 1..1_000, do: {:user, "k#{i}", "v#{i}"}

      assert publish_props(publish(props)) == %{
               "User-Property": for(i <- 1..1_000, do: {"k#{i}", "v#{i}"})
             }
    end

    test "equal keys and equal pairs all stay, in order" do
      props = [
        {:user, "a", "2"},
        {:user, "b", "1"},
        {:user, "a", "1"},
        {:user, "a", "2"},
        {:user, "", ""}
      ]

      assert publish_props(publish(props)) == %{
               "User-Property": [{"a", "2"}, {"b", "1"}, {"a", "1"}, {"a", "2"}, {"", ""}]
             }
    end

    test "user properties between other properties, with two subscription identifiers" do
      props = [
        {:user, "k1", "v1"},
        {:"Payload-Format-Indicator", 1},
        {:"Subscription-Identifier", 5},
        {:user, "k2", "v2"},
        {:"Subscription-Identifier", 300},
        {:"Correlation-Data", <<0, 255>>},
        {:user, "k3", "v3"}
      ]

      assert publish_props(publish(props)) == %{
               "User-Property": [{"k1", "v1"}, {"k2", "v2"}, {"k3", "v3"}],
               "Payload-Format-Indicator": 1,
               "Subscription-Identifier": [5, 300],
               "Correlation-Data": <<0, 255>>
             }
    end

    test "the topic and the payload after the user properties stay the same" do
      packet = parse!(publish([{:user, "k1", "v1"}, {:user, "k2", "v2"}], "payload"))
      assert mqtt_packet(packet, :payload) == "payload"
      assert mqtt_packet_publish(mqtt_packet(packet, :variable), :topic_name) == "a/b"
    end

    test "a packet that comes in small parts gives the same value" do
      bin = publish(for(i <- 1..500, do: {:user, "k#{i}", "v"}), "payload")
      <<head::binary-size(1), rest::binary>> = bin
      parts = for <<part::binary-size(7) <- rest>>, do: part
      tail = binary_part(rest, 7 * length(parts), byte_size(rest) - 7 * length(parts))

      # The last part can be empty: then the packet is complete before it.
      parts = if tail == "", do: parts, else: parts ++ [tail]
      {last, parts} = List.pop_at(parts, -1)

      cont =
        Enum.reduce([head | parts], state(), fn part, cont ->
          assert {:more, cont} = :emqtt_frame.parse(part, cont)
          cont
        end)

      assert {:ok, packet, "", _} = :emqtt_frame.parse(last, cont)
      assert packet == parse!(bin)
    end

    property "each list of properties gives the expected map" do
      check all(props <- properties(), payload <- binary(max_length: 8)) do
        assert publish_props(publish(props, payload)) == expected(props)
      end
    end
  end

  describe "user properties in other packets" do
    @pairs [{"z", "1"}, {"a", "2"}, {"z", "1"}, {"m", "3"}]

    test "CONNACK keeps the order" do
      connack =
        mqtt_packet_connack(
          ack_flags: 0,
          reason_code: 0,
          properties: %{"User-Property": @pairs, "Receive-Maximum": 10}
        )

      packet = mqtt_packet(header: mqtt_packet_header(type: @connack), variable: connack)
      parsed = packet |> :emqtt_frame.serialize(5) |> IO.iodata_to_binary() |> parse!()

      assert parsed |> mqtt_packet(:variable) |> mqtt_packet_connack(:properties) ==
               %{"User-Property": @pairs, "Receive-Maximum": 10}
    end

    test "CONNECT keeps the order in the properties and in the will properties" do
      will_pairs = Enum.drop(@pairs, 1)

      connect =
        mqtt_packet_connect(
          proto_ver: 5,
          clientid: "c",
          properties: %{"User-Property": @pairs},
          will_flag: true,
          will_topic: "w",
          will_payload: "p",
          will_props: %{"User-Property": will_pairs}
        )

      packet = mqtt_packet(header: mqtt_packet_header(type: @connect), variable: connect)
      parsed = packet |> :emqtt_frame.serialize(5) |> IO.iodata_to_binary() |> parse!()
      variable = mqtt_packet(parsed, :variable)

      assert mqtt_packet_connect(variable, :properties) == %{"User-Property": @pairs}
      assert mqtt_packet_connect(variable, :will_props) == %{"User-Property": will_pairs}
    end
  end

  # --- Generators ---

  # User properties (short keys, so equal keys are frequent) and subscription identifiers can
  # repeat. Each other property is there one time at most. The sequence is random.
  defp properties do
    key = string([?a..?c], max_length: 2)

    user = tuple({constant(:user), key, string(:alphanumeric, max_length: 3)})
    id = tuple({constant(:"Subscription-Identifier"), integer(1..268_435_455)})

    single =
      one_of([
        tuple({constant(:"Payload-Format-Indicator"), integer(0..1)}),
        tuple({constant(:"Message-Expiry-Interval"), integer(0..0xFFFFFFFF)}),
        tuple({constant(:"Content-Type"), string(:alphanumeric, max_length: 5)}),
        tuple({constant(:"Response-Topic"), string(:alphanumeric, min_length: 1)}),
        tuple({constant(:"Correlation-Data"), binary(max_length: 5)}),
        tuple({constant(:"Topic-Alias"), integer(1..65_535)})
      ])

    gen all(
          singles <- uniq_list_of(single, uniq_fun: &elem(&1, 0), max_length: 6, max_tries: 50),
          many <- list_of(frequency([{4, user}, {1, id}]), max_length: 20),
          seed <- integer(0..1_000_000)
        ) do
      # A stable shuffle from the seed, so a failure can be repeated and made smaller.
      (singles ++ many)
      |> Enum.with_index()
      |> Enum.sort_by(fn {_, i} -> :erlang.phash2({seed, i}) end)
      |> Enum.map(&elem(&1, 0))
    end
  end
end
