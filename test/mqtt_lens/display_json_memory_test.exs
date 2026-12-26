defmodule MqttLens.DisplayJsonMemoryTest do
  @moduledoc """
  The JSON view of `MqttLens.Display` needs a small quantity of memory for each source
  (ml-v86, criteria 1, 2, 3 and 5).

  Spec: features/web-security.md#rendering-untrusted-content-t5-t20.

  ## Contract of `Display.json/2`

    * Each source of at most 65 536 bytes and 64 levels works in a process with a heap limit
      of 32 MiB. Binaries count too, as in `MqttLensWeb.TopicsLive`.
    * The output is the pretty form of Jason for the decoded value: its first 65 536 bytes,
      cut at a code point boundary and then sanitized. `cut` tells if the full pretty form
      has more than 65 536 bytes.
    * A fault in the source is an error, also when the output is full before the fault.

  ## Tests that also pass on the code before this task (controls)

  All tests, except the tests of "criterion 1" for sources with many nested levels and the
  property of "criterion 1". The controls protect the current behaviour from the change.

  The sources have only integers as numbers, and the tests do not use the key
  `duplicate_keys` of the result as a fixed value: ml-y05.35.2.4 changes these parts.

  Not async: the tests measure time, and the reference needs much memory.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias MqttLens.Display

  @max 65_536
  @max_depth 64
  @heap_mib 32

  # --- sources ----------------------------------------------------------------------------

  defp arrays(depth), do: {String.duplicate("[", depth), String.duplicate("]", depth)}
  defp objects(depth), do: {String.duplicate(~s({"a":), depth), String.duplicate("}", depth)}

  # As many copies of `unit` as fit in a source of @max bytes, with a comma between them.
  defp fill({open, close}, unit) do
    count = div(@max - byte_size(open <> close) + 1, byte_size(unit) + 1)
    open <> repeat(unit, count) <> close
  end

  defp repeat(unit, count), do: Enum.map_join(1..count, ",", fn _ -> unit end)

  # One string with as many copies of `text` as fit.
  defp long_string(text),
    do: ~s(") <> String.duplicate(text, div(@max - 2, byte_size(text))) <> ~s(")

  # An object with a different key in each entry.
  defp many_keys(count, value),
    do: "{" <> Enum.map_join(1..count, ",", &~s("#{Integer.to_string(&1, 36)}":#{value})) <> "}"

  defp nest({open, close}, content), do: open <> content <> close

  # 63 levels around many small values.
  defp heavy(:arrays_integers), do: fill(arrays(63), "1")
  defp heavy(:arrays_integers_64), do: fill(arrays(64), "1")
  defp heavy(:arrays_empty_arrays), do: fill(arrays(63), "[]")
  defp heavy(:arrays_empty_objects), do: fill(arrays(63), "{}")
  defp heavy(:arrays_empty_strings), do: fill(arrays(63), ~s(""))
  defp heavy(:arrays_literals), do: fill(arrays(63), "null")
  defp heavy(:arrays_one_key_objects), do: fill(arrays(63), ~s({"":1}))
  defp heavy(:arrays_duplicate_keys), do: fill(arrays(63), ~s({"":1,"":1}))
  defp heavy(:objects_integers), do: 62 |> objects() |> nest("[1") |> fill_rest("]")
  # Many chains, and each chain has all levels.
  defp heavy(:array_chains), do: fill(arrays(1), nest(arrays(63), ""))
  defp heavy(:object_chains), do: fill(arrays(1), nest(objects(63), "1"))

  defp light(:flat_integers), do: fill(arrays(1), "1")
  defp light(:flat_arrays), do: fill(arrays(1), "[]")
  defp light(:flat_objects), do: fill(arrays(1), "{}")
  defp light(:flat_one_key_objects), do: fill(arrays(1), ~s({"":1}))
  defp light(:many_keys), do: many_keys(7_000, "1")
  defp light(:many_keys_objects), do: many_keys(7_000, "{}")
  defp light(:one_key_many_times), do: fill({"{", "}"}, ~s("":1))
  defp light(:one_integer), do: String.duplicate("7", @max)
  defp light(:long_string), do: long_string("a")
  defp light(:long_string_emoji), do: long_string("😀")
  defp light(:escapes_newline), do: long_string(~S(\n))
  defp light(:escapes_quote), do: long_string(~S(\"))
  defp light(:escapes_control), do: long_string(~S(\u0000))
  defp light(:escapes_invisible), do: long_string(~S(\u200b))
  defp light(:invisible_one_byte), do: long_string("\d")
  defp light(:invisible_two_bytes), do: long_string("\u00AD")
  defp light(:invisible_three_bytes), do: long_string("\u200B")
  defp light(:invisible_four_bytes), do: long_string("\u{E0001}")
  defp light(:invisible_short_strings), do: fill(arrays(1), ~s("\u00AD"))

  @heavy [
    :arrays_integers,
    :arrays_integers_64,
    :arrays_empty_arrays,
    :arrays_empty_objects,
    :arrays_empty_strings,
    :arrays_literals,
    :arrays_one_key_objects,
    :arrays_duplicate_keys,
    :objects_integers,
    :array_chains,
    :object_chains
  ]
  @light [
    :flat_integers,
    :flat_arrays,
    :flat_objects,
    :flat_one_key_objects,
    :many_keys,
    :many_keys_objects,
    :one_key_many_times,
    :one_integer,
    :long_string,
    :long_string_emoji,
    :escapes_newline,
    :escapes_quote,
    :escapes_control,
    :escapes_invisible,
    :invisible_one_byte,
    :invisible_two_bytes,
    :invisible_three_bytes,
    :invisible_four_bytes,
    :invisible_short_strings
  ]

  # Puts ",1" as many times as fit before the end of `[1` in the middle of `source`.
  defp fill_rest(source, close) do
    [open, rest] = String.split(source, "[1")
    fill({open <> "[", close <> rest}, "1")
  end

  # --- the reference: the full pretty form, then the cut --------------------------------------

  defp pretty(payload) do
    {value, _acc, ""} = JSON.decode(payload, [], integer: &String.to_integer/1)
    Jason.encode!(value, pretty: true)
  end

  defp reference(payload) do
    pretty = pretty(payload)

    %{
      data: pretty |> first_bytes() |> Display.sanitize(:payload),
      size: byte_size(payload),
      cut: byte_size(pretty) > @max
    }
  end

  defp first_bytes(text) when byte_size(text) <= @max, do: text
  defp first_bytes(text), do: text |> binary_part(0, @max) |> drop_part_of_character()

  defp drop_part_of_character(text) do
    if String.valid?(text),
      do: text,
      else: text |> binary_part(0, byte_size(text) - 1) |> drop_part_of_character()
  end

  # Compares with a short message: the outputs are too long for a message of ExUnit.
  defp assert_reference(result, payload, name) do
    assert {:ok, shown} = result, "#{name}: no output"
    expected = reference(payload)

    assert Map.take(shown, [:size, :cut]) == Map.take(expected, [:size, :cut]), "#{name}"

    same = :binary.longest_common_prefix([shown.data, expected.data])

    assert shown.data === expected.data,
           "#{name}: byte #{same} is different (#{byte_size(shown.data)} bytes, " <>
             "expected #{byte_size(expected.data)}): " <>
             inspect({part(shown.data, same), part(expected.data, same)})
  end

  defp part(data, from), do: binary_part(data, from, min(40, byte_size(data) - from))

  # --- one call in a new process ----------------------------------------------------------------

  # The result of Display.json/1 in a process with a heap limit, or :memory_limit.
  defp limited(payload) do
    parent = self()
    ref = make_ref()

    # The same flag as in TopicsLive, with a smaller size.
    heap = %{
      size: div(@heap_mib * 1_048_576, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }

    {_pid, monitor} =
      :erlang.spawn_opt(fn -> send(parent, {ref, Display.json(payload)}) end, [
        :monitor,
        max_heap_size: heap
      ])

    receive do
      {:DOWN, ^monitor, :process, _pid, :normal} -> receive do: ({^ref, result} -> result)
      {:DOWN, ^monitor, :process, _pid, :killed} -> :memory_limit
      {:DOWN, ^monitor, :process, _pid, _reason} -> flunk("Display.json raised")
    end
  end

  defp assert_in_limit(payload, name) do
    assert byte_size(payload) <= @max
    result = limited(payload)
    assert result != :memory_limit, "#{name}: needs more than #{@heap_mib} MiB"
    result
  end

  # --- generators -------------------------------------------------------------------------------

  # Few different characters, so that equal keys come often.
  defp short_text do
    characters = [?a, ?b, ?", ?\\, ?/, ?{, ?1, 0x0A, 0x7F, 0xE9, 0x202E, 0x20AC, 0x1F600]
    map(list_of(member_of(characters), max_length: 4), &List.to_string/1)
  end

  defp string_source do
    map({short_text(), boolean()}, fn {text, escape?} ->
      Jason.encode!(text, escape: if(escape?, do: :unicode_safe, else: :json))
    end)
  end

  # The source text of a small JSON value with at most 4 levels.
  defp unit, do: unit(4)

  defp unit(0) do
    one_of([
      map(integer(), &Integer.to_string/1),
      string_source(),
      member_of(["true", "false", "null", "[]", "{ }"])
    ])
  end

  defp unit(levels) do
    entry = map({string_source(), unit(levels - 1)}, fn {key, value} -> key <> " :" <> value end)

    frequency([
      {2, unit(0)},
      {1, map(list_of(unit(levels - 1), max_length: 4), &("[" <> Enum.join(&1, " ,") <> "]"))},
      {1, map(list_of(entry, max_length: 4), &("{" <> Enum.join(&1, ",\n") <> "}"))}
    ])
  end

  # The open and the close part of 1 to 59 levels: with a unit, at most 64.
  defp wrapper do
    map(list_of(member_of([:array, :object]), max_length: 58), fn kinds ->
      open = Enum.map_join(kinds, &if(&1 == :array, do: "[", else: ~s({"k":)))
      close = kinds |> Enum.reverse() |> Enum.map_join(&if(&1 == :array, do: "]", else: "}"))
      {open <> "[", "]" <> close}
    end)
  end

  # Copies of a unit in nested levels. The full pretty form has about `target` bytes, if the
  # source stays in the limit.
  defp big_source(targets) do
    gen all(
          {open, close} <- wrapper(),
          unit <- unit(),
          pad <- integer(0..60),
          target <- targets
        ) do
      start = ~s("#{String.duplicate("x", pad)}",)
      one = byte_size(pretty(open <> start <> unit <> close))
      two = byte_size(pretty(open <> start <> unit <> "," <> unit <> close))

      room = @max - byte_size(open <> start <> close)
      count = min(div(target - one, two - one) + 1, div(room, byte_size(unit) + 1))
      open <> start <> repeat(unit, max(count, 1)) <> close
    end
  end

  # --- criterion 1 --------------------------------------------------------------------------------

  describe "criterion 1: a heap limit of 32 MiB is sufficient for many nested levels:" do
    for name <- @heavy do
      test "#{name}" do
        payload = heavy(unquote(name))
        payload |> assert_in_limit(unquote(name)) |> assert_reference(payload, unquote(name))
      end
    end

    property "copies of any small value in nested levels" do
      check all(payload <- big_source(constant(100 * @max)), max_runs: 60) do
        assert {:ok, _shown} = assert_in_limit(payload, "a generated source")
      end
    end
  end

  describe "criterion 1: a heap limit of 32 MiB is sufficient (control):" do
    for name <- @light do
      test "#{name}" do
        payload = light(unquote(name))
        payload |> assert_in_limit(unquote(name)) |> assert_reference(payload, unquote(name))
      end
    end

    test "a source with a fault at its end" do
      for name <- [:arrays_integers, :arrays_empty_arrays, :arrays_one_key_objects] do
        payload = heavy(name)
        bad = binary_part(payload, 0, byte_size(payload) - 1)
        assert assert_in_limit(bad, name) == {:error, :invalid_json}
      end
    end
  end

  # --- criterion 2 --------------------------------------------------------------------------------

  describe "criterion 2: the output is the first part of the full pretty form (control)" do
    property "for sources with an output near the limit and far above it" do
      targets = one_of([integer(1..@max), integer(65_000..66_500), integer(@max..(6 * @max))])

      check all(payload <- big_source(targets), max_runs: 150) do
        assert_reference(Display.json(payload), payload, "a generated source")
      end
    end

    property "for small sources" do
      check all(payload <- unit(), max_runs: 300) do
        assert_reference(Display.json(payload), payload, "a generated source")
      end
    end

    # The part before the units moves the cut over each byte of the pretty form of a unit.
    test "at each position of the cut in a value" do
      unit = ~S({"ké":["é😀\n",-12,true,{},[]],"b\"":{"c":null},"b\"":0})
      period = byte_size(pretty("[#{unit},#{unit}]")) - byte_size(pretty("[#{unit}]"))
      units = repeat(unit, div(@max, period) + 1)

      for pad <- 0..(period - 1) do
        payload = ~s(["#{String.duplicate("x", pad)}",#{units}])
        assert {:ok, %{cut: true}} = result = Display.json(payload)
        assert_reference(result, payload, "pad #{pad}")
      end
    end

    test "when the full pretty form has one byte less, the same size, or one byte more" do
      for tail <- [
            "1",
            "-10",
            "true",
            ~s(""),
            ~s("é"),
            "[]",
            "{}",
            "[[[[1]]]]",
            ~s({"a":1}),
            ~s({"a":{"b":[]}}),
            ~s({"a":1,"a":2})
          ],
          bytes <- (@max - 1)..(@max + 1) do
        base = byte_size(pretty(~s(["",#{tail}])))
        payload = ~s(["#{String.duplicate("x", bytes - base)}",#{tail}])

        assert byte_size(pretty(payload)) == bytes
        assert {:ok, %{cut: cut, data: data}} = result = Display.json(payload)
        assert cut == bytes > @max
        assert byte_size(data) == min(bytes, @max)
        assert_reference(result, payload, "#{tail} with #{bytes} bytes")
      end
    end

    test "when the cut is in a character of a long string or a long key" do
      sizes =
        for character <- ["é", "€", "😀"],
            pad <- 0..3,
            {open, close} <- [{"[1,", "]"}, {"{", ":1}"}] do
          room = @max - 2 - pad - byte_size(open <> close)
          text = String.duplicate(character, div(room, byte_size(character)))
          # The units before the string make the pretty form longer than the source.
          text = binary_part(text, 0, byte_size(text) - 120 * byte_size(character))
          before = if open == "[1,", do: "[" <> repeat("1", 100) <> ",", else: "{"
          padded = String.duplicate("x", pad) <> text
          payload = before <> ~s("#{padded}") <> close
          payload = if open == "{", do: nest(arrays(40), payload), else: payload

          assert {:ok, %{data: data, cut: true}} = result = Display.json(payload)
          assert_reference(result, payload, "#{character} with pad #{pad}")
          byte_size(data)
        end

      # Some of the cuts are in a character, so the output is shorter than the limit.
      assert Enum.any?(sizes, &(&1 < @max))
    end

    test "with the size option" do
      payload = heavy(:array_chains)
      expected = %{reference(payload) | size: 99}
      assert {:ok, shown} = Display.json(payload, size: 99)
      assert Map.take(shown, [:size, :cut]) == Map.take(expected, [:size, :cut])
      assert shown.data === expected.data, "the output is different"
    end
  end

  # --- criterion 3 --------------------------------------------------------------------------------

  describe "criterion 3: the source behind the display limit counts too (control)" do
    # The pretty form of the values before `tail` is longer than the limit.
    defp behind(tail) do
      {open, close} = arrays(@max_depth - 2)
      open <> repeat("1", 2_000) <> tail <> close
    end

    test "a JSON fault gives :invalid_json" do
      assert {:ok, %{cut: true}} = Display.json(behind(~S(,{"a":"b\n"})))

      for tail <- [
            ",",
            ",,1",
            " 1",
            ",01",
            ",1.",
            ",-",
            ",1e",
            ",tru",
            ",nulll",
            ",'a'",
            ~s(,"),
            ~s(,"\n"),
            ~S(,"\x"),
            ~S(,"\u12g4"),
            ~S(,"\ud800"),
            ",{",
            ",}",
            ",{1:1}",
            ~s(,{"a"}),
            ~s(,{"a":}),
            ~s(,{"a":1,}),
            ~s(,{"a":1 "b":2}),
            ~s(,{"a":1,"a":}),
            ",[1}",
            ",[1",
            "]"
          ] do
        assert Display.json(behind(tail)) == {:error, :invalid_json}, tail
      end

      for rest <- ["]", "1", " x", "{}", ","] do
        assert Display.json(behind("") <> rest) == {:error, :invalid_json}, rest
      end

      assert {:ok, %{cut: true}} = Display.json(behind("") <> " \t\r\n")
    end

    test "the other errors stay the same" do
      assert Display.json(behind(",[[1]]")) |> elem(0) == :ok
      assert Display.json(behind(",[[[1]]]")) == {:error, :too_deep}
      assert Display.json(behind(~s(,"\xFF"))) == {:error, :not_text}
      assert Display.json(behind(""), truncated: true) == {:error, :too_large}

      payload = heavy(:arrays_integers)
      spaces = String.duplicate(" ", @max + 1 - byte_size(payload))
      assert Display.json(payload <> spaces) == {:error, :too_large}
    end

    # With and without the key duplicate_keys: a pair behind the limit is found as a pair in a
    # short source.
    test "a duplicate key is found" do
      short = flag(~s({"a":1,"a":2}))
      assert flag(behind(~s(,{"a":1,"b":2}))) == []

      for tail <- [~s(,{"a":1,"a":2}), ~S(,[{"a":1,"\u0061":2}])] do
        assert {:ok, %{cut: true}} = Display.json(behind(tail))
        assert flag(behind(tail)) == short, tail
      end
    end

    # The value of the key duplicate_keys in a list, or an empty list.
    defp flag(payload) do
      assert {:ok, shown} = Display.json(payload)
      for {:duplicate_keys, value} <- Map.to_list(shown), do: value
    end

    test "the first value of a key stays when a second one comes behind the limit" do
      text = String.duplicate("x", 60_000)

      for middle <- [~s("m":"#{text}"), ~s("m":[#{repeat("1", 20_000)}])] do
        payload = ~s({"a":"first",#{middle},"a":"second"})
        assert {:ok, shown} = result = Display.json(payload)
        assert String.starts_with?(shown.data, ~s({\n  "a": "first",\n  "m": ))
        assert_reference(result, payload, "a key two times")
      end
    end

    test "entries of an equal key do not count for the limit" do
      value = "[" <> repeat("1", 10_000) <> "]"
      payload = ~s({"a":1,"a":#{value},"a":#{value},"b":2})

      assert {:ok, %{data: data, cut: false}} = Display.json(payload)
      assert data == ~s({\n  "a": 1,\n  "b": 2\n})
    end
  end

  # --- criterion 5 --------------------------------------------------------------------------------

  describe "criterion 5: the time (control)" do
    # The lowest time and the lowest reductions of some calls, each in a new process.
    defp cost(fun) do
      runs =
        for _ <- 1..3 do
          fn ->
            before = reductions()
            {time, _result} = :timer.tc(fun)
            {time, reductions() - before}
          end
          |> Task.async()
          |> Task.await(30_000)
        end

      {times, reductions} = Enum.unzip(runs)
      {Enum.min(times), Enum.min(reductions)}
    end

    defp reductions, do: self() |> Process.info(:reductions) |> elem(1)

    # The reference makes the full pretty form, as the code before this task. The factors are
    # for the noise of the machine.
    test "of the worst source is not longer than the time of the full pretty form" do
      payload = heavy(:arrays_integers)
      {full_time, full_reductions} = cost(fn -> reference(payload) end)

      sources = Enum.map(@heavy, &{&1, heavy(&1)}) ++ Enum.map(@light, &{&1, light(&1)})

      for {name, payload} <- sources do
        {time, reductions} = cost(fn -> Display.json(payload) end)
        assert time <= full_time * 1.5, "#{name}: #{time} us, full form #{full_time} us"

        assert reductions <= full_reductions * 1.25,
               "#{name}: #{reductions} reductions, full form #{full_reductions}"
      end
    end
  end
end
