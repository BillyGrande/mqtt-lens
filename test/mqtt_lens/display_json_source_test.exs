defmodule MqttLens.DisplayJsonSourceTest do
  @moduledoc """
  The JSON view of `MqttLens.Display` tells about a duplicate key and shows each number as
  the source has it (ml-y05.35.2.4, criteria 1, 3, 4 and 5).

  Spec: features/web-security.md#rendering-untrusted-content-t5-t20.

  ## Contract of `Display.json/2`

    * An object at any level has two equal keys: the `:ok` map has `duplicate_keys: true`. The
      keys are compared after the decode of the escapes. The view shows one entry for the key,
      with the first value of the source.
    * No object has two equal keys: the `:ok` map has only `data`, `size` and `cut`.
    * An `:error` result is the same with and without a duplicate key.
    * A number shows with the characters of the source. Each number of the JSON grammar is
      valid, also `1e400`.
    * All other parts of the output are the pretty form of Jason for the decoded value, cut at
      65 536 bytes and then sanitized.

  ## Tests that also pass on the code before this task (controls)

  "no duplicate key", "errors stay the same", "what stays the same" and the cost tests. They
  protect the current behaviour from the change.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MqttLens.Display

  @max 65_536
  @max_depth 64

  defp data!(payload) do
    assert {:ok, %{data: data}} = Display.json(payload)
    data
  end

  # The result with a duplicate key, for a source that is not cut.
  defp duplicate(payload, data),
    do: {:ok, %{data: data, size: byte_size(payload), cut: false, duplicate_keys: true}}

  defp plain(payload, data), do: {:ok, %{data: data, size: byte_size(payload), cut: false}}

  describe "criterion 1: a duplicate key" do
    test "gives duplicate_keys: true and one entry with the first value" do
      payload = ~s({"setpoint":20,"setpoint":95})
      assert Display.json(payload) == duplicate(payload, ~s({\n  "setpoint": 20\n}))
    end

    test "is found when both values are equal, and when it comes three times" do
      for payload <- [~s({"a":1,"a":1}), ~s({"a":1,"a":2,"a":3})] do
        assert Display.json(payload) == duplicate(payload, ~s({\n  "a": 1\n}))
      end
    end

    test "is found when other keys are between the two entries" do
      payload = ~s({"a":1,"b":2,"c":3,"a":4})
      expected = ~s({\n  "a": 1,\n  "b": 2,\n  "c": 3\n})
      assert Display.json(payload) == duplicate(payload, expected)
    end

    test "is compared after the decode of the escapes" do
      for {payload, key} <- [
            {~S({"a":1,"\u0061":2}), "a"},
            {~S({"\u0061":1,"a":2}), "a"},
            {~S({"\u00e9":1,"é":2}), "é"},
            {~S({"\u00E9":1,"\u00e9":2}), "é"},
            {~S({"a/b":1,"a\/b":2}), "a/b"},
            {~S({"\ud83d\ude00":1,"😀":2}), "😀"},
            {~S({"\n":1,"\u000a":2}), ~S(\n)},
            {~S({"\"":1,"\u0022":2}), ~S(\")},
            {~S({"\\":1,"\u005c":2}), ~S(\\)}
          ] do
        assert Display.json(payload) == duplicate(payload, ~s({\n  "#{key}": 1\n})), payload
      end
    end

    test "is found for the empty key and with white space in the source" do
      for payload <- [~s({"":1,"":2}), ~s( {\n"" : 1 ,\r\n\t"" : 2 } )] do
        assert Display.json(payload) == duplicate(payload, ~s({\n  "": 1\n}))
      end
    end

    test "is found at each level" do
      for payload <- [
            ~s([{"a":1,"a":2}]),
            ~s([1,[2,{"x":{"a":1,"a":2}}]]),
            ~s({"x":{"a":1,"a":2},"y":1}),
            ~s({"x":1,"y":{"a":1,"a":2}}),
            ~s([{"a":1},{"a":1},{"a":1,"a":2},{"a":1}])
          ] do
        assert {:ok, %{duplicate_keys: true}} = Display.json(payload), payload
      end
    end

    test "is found at the deepest level that is shown" do
      open = String.duplicate("[", @max_depth - 1)
      close = String.duplicate("]", @max_depth - 1)

      assert {:ok, %{duplicate_keys: true}} =
               Display.json(open <> ~s({"a":1,"a":2}) <> close)
    end

    test "is found when the values are objects, arrays or strings" do
      payload = ~s({"a":{"x":1},"a":{"y":[2]}})
      expected = ~s({\n  "a": {\n    "x": 1\n  }\n})
      assert Display.json(payload) == duplicate(payload, expected)

      payload = ~s({"a":"}","a":"\\""})
      assert Display.json(payload) == duplicate(payload, ~s({\n  "a": "}"\n}))
    end

    # An Erlang map with more than 32 keys has a different form.
    test "is found in an object with many keys" do
      entries = Enum.map_join(1..100, ",", &~s("k#{&1}":#{&1}))

      assert {:ok, %{duplicate_keys: true, data: data}} =
               Display.json(~s({#{entries},"k50":"second"}))

      assert data =~ ~s("k50": 50)
      refute data =~ "second"
    end

    test "is found when the output is cut, also behind the cut" do
      # The source has 18 bytes more than the text, and the pretty form has more white space.
      text = String.duplicate("x", @max - 18)

      for payload <- [
            ~s([{"a":1,"a":2},"#{text}"]),
            ~s(["#{text}",{"a":1,"a":2}])
          ] do
        assert byte_size(payload) == @max
        assert {:ok, %{cut: true, duplicate_keys: true, data: data}} = Display.json(payload)
        assert byte_size(data) == @max
      end
    end

    test "gives an output that is sanitized" do
      payload = ~s({"a\u202E":"\u200B","a\\u202e":2})
      expected = ~s({\n  "a⟨U+202E⟩": "⟨U+200B⟩"\n})
      assert Display.json(payload) == duplicate(payload, expected)
    end

    test "keeps the size option" do
      assert {:ok, %{size: 99, duplicate_keys: true}} =
               Display.json(~s({"a":1,"a":2}), size: 99)
    end
  end

  describe "criterion 1: no duplicate key (control)" do
    test "gives the result map with no new key" do
      payload = ~s({"a":1,"b":[true,null]})
      expected = ~s({\n  "a": 1,\n  "b": [\n    true,\n    null\n  ]\n})
      assert Display.json(payload) == plain(payload, expected)

      for payload <- ["{}", "[]", "1", "null", ~s("a")] do
        assert Display.json(payload) == plain(payload, payload)
      end
    end

    test "equal keys in different objects are not duplicates" do
      for payload <- [
            ~s([{"a":1},{"a":2}]),
            ~s({"a":{"a":{"a":1}}}),
            ~s({"x":{"a":1},"y":{"a":2},"a":3}),
            ~s({"a":[{"a":1},{"a":2}],"b":{"a":1}})
          ] do
        assert {:ok, result} = Display.json(payload)
        assert result |> Map.keys() |> Enum.sort() == [:cut, :data, :size], payload
      end
    end

    test "keys that are not equal after the decode are not duplicates" do
      for payload <- [
            ~s({"a":1,"A":2}),
            ~s({"a":1,"a ":2}),
            # One character, and the letter with a combining mark.
            ~S({"\u00e9":1,"e\u0301":2}),
            ~s({"1":1,"1.0":2,"1e0":3}),
            # The text of an escape: the backslash is escaped.
            ~S({"a":1,"\\u0061":2}),
            # The two keys show the same text, but only one has the real character.
            ~s({"a\u202E":1,"a⟨U+202E⟩":2})
          ] do
        assert {:ok, result} = Display.json(payload)
        assert result |> Map.keys() |> Enum.sort() == [:cut, :data, :size], payload
      end
    end

    test "text in a string is not a key" do
      for payload <- [
            ~S({"a":"\"a\":1,\"a\":2"}),
            ~S(["a","a","{\"a\":1,\"a\":2}"]),
            ~s({"a":"a","b":"a"})
          ] do
        assert {:ok, result} = Display.json(payload)
        assert result |> Map.keys() |> Enum.sort() == [:cut, :data, :size], payload
      end
    end
  end

  describe "criterion 3: a number shows with the characters of the source" do
    @numbers [
      "1e-999",
      "-1e-999",
      "1.0",
      "1E5",
      "1e5",
      "1E+5",
      "1e+05",
      "1e-05",
      "-0",
      "-0.0",
      "-0e0",
      "0.10",
      "1.50",
      "100.000",
      "12345678901234567890",
      "0.30000000000000004441",
      "3.141592653589793238462643383279",
      "1e400",
      "-1e400",
      "1.5E+999999999999",
      "123456789e123456789"
    ]

    test "at the top level, also with white space around it" do
      for number <- @numbers do
        assert Display.json(number) == plain(number, number)
        assert data!(" \t\r\n#{number}\n ") == number
      end
    end

    test "in an array and in an object" do
      for number <- @numbers do
        payload = ~s([#{number},{"a":#{number} , "b":[ #{number}\n]}])

        expected =
          ~s([\n  #{number},\n  {\n    "a": #{number},\n    "b": [\n      #{number}\n    ]\n  }\n])

        assert Display.json(payload) == plain(payload, expected)
      end
    end

    test "different numbers stay in their places" do
      payload = "[" <> Enum.join(@numbers, ",") <> "]"
      expected = "[\n" <> Enum.map_join(@numbers, ",\n", &("  " <> &1)) <> "\n]"
      assert Display.json(payload) == plain(payload, expected)
    end

    test "in the entry of a duplicate key" do
      payload = ~s({"a":1.50,"a":1e400})
      assert Display.json(payload) == duplicate(payload, ~s({\n  "a": 1.50\n}))
    end

    test "with all digits of the largest source" do
      for number <- [
            "0." <> String.duplicate("7", @max - 2),
            "1e" <> String.duplicate("9", @max - 2)
          ] do
        # No assert with ==, because its message would show the whole number.
        assert {:ok, %{data: data, size: @max, cut: false}} = Display.json(number)
        assert data === number, "the output has #{byte_size(data)} bytes"
      end
    end

    test "and the cut rule uses the output with these characters" do
      # 60 001 bytes in the source, 7 bytes for each number in the pretty output.
      payload = "[" <> Enum.map_join(1..15_000, ",", fn _ -> "1E5" end) <> "]"
      assert {:ok, %{data: data, cut: true} = result} = Display.json(payload)
      assert data == binary_part("[\n" <> String.duplicate("  1E5,\n", 15_000), 0, @max)
      refute Map.has_key?(result, :duplicate_keys)
    end

    # A string must not change into a number, and a number must not change into a string.
    test "a string or a key with the text of a number stays a string" do
      for number <- @numbers do
        payload = ~s({"#{number}":["#{number}",#{number}]})
        expected = ~s({\n  "#{number}": [\n    "#{number}",\n    #{number}\n  ]\n})
        assert Display.json(payload) == plain(payload, expected)
      end
    end
  end

  describe "criterion 4: the errors stay the same (control)" do
    test "text that is not a number of the JSON grammar gives :invalid_json" do
      for bad <- [
            "01",
            "-01",
            "00",
            "1.",
            "1.e5",
            ".5",
            "-.5",
            "+1",
            "-",
            "--1",
            "1e",
            "1e+",
            "1E-",
            "1e5.5",
            "1e5e5",
            "1.2.3",
            "0x1",
            "1_000",
            "1f",
            "-a",
            "1 2",
            "-Infinity",
            "1e400 2",
            "1e400x",
            "１"
          ],
          payload <- [bad, "[#{bad}]", ~s({"a":#{bad}})] do
        assert Display.json(payload) == {:error, :invalid_json}, payload
      end
    end

    test "a duplicate key does not hide an error" do
      for bad <- [
            ~s({"a":1,"a":2),
            ~s({"a":1,"a":2,}),
            ~s({"a":1,"a":}),
            ~s({"a":1,"a"}),
            ~s({"a":1 "a":2}),
            ~s({"a":1,"a":2}]),
            ~s({"a":1,"a":2} {}),
            ~s([{"a":1,"a":2},01]),
            ~S({"a":1,"a":2,"\ud800":3}),
            ~s({"a":1,"a":"\n"})
          ] do
        assert Display.json(bad) == {:error, :invalid_json}, bad
      end

      pair = ~s({"a":1,"a":2})
      deep = String.duplicate("[", @max_depth) <> pair <> String.duplicate("]", @max_depth)
      assert Display.json(deep) == {:error, :too_deep}
      assert Display.json(pair <> String.duplicate(" ", @max)) == {:error, :too_large}
      assert Display.json(pair, truncated: true, size: 99) == {:error, :too_large}
      assert Display.json(~s({"a":1,"a":") <> <<0xFF>> <> ~s("})) == {:error, :not_text}
    end
  end

  describe "criterion 4: what stays the same (control)" do
    test "strings and escapes" do
      payload = ~S(["a\/b","\u00e9\ud83d\ude00","\"\\\b\f\n\r\t","\u0001\u007f","<&>'"])

      shown = [~S("a/b"), ~S("é😀"), ~S("\"\\\b\f\n\r\t"), ~S("\u0001⟨U+007F⟩"), ~S("<&>'")]
      expected = "[\n" <> Enum.map_join(shown, ",\n", &("  " <> &1)) <> "\n]"
      assert Display.json(payload) == plain(payload, expected)
    end

    test "the key sequence is the sequence of the decoded map" do
      for count <- [3, 32, 33, 200] do
        payload = "{" <> Enum.map_join(count..1//-1, ",", &~s("k#{&1}":#{&1})) <> "}"
        expected = Jason.encode!(JSON.decode!(payload), pretty: true)
        assert Display.json(payload) == plain(payload, expected)
      end
    end
  end

  # --- the model of the property ----------------------------------------------------------
  #
  # A generated tree has {:number, text}, {:string, text}, {:array, list} and
  # {:object, [{key, value}]}. The test makes the source and the expected result from it.

  defp number do
    gen all(
          sign <- member_of(["", "-"]),
          whole <- one_of([constant("0"), map(positive_integer(), &Integer.to_string/1)]),
          fraction <- one_of([constant(""), map(digits(), &("." <> &1))]),
          exponent <- one_of([constant(""), exponent()])
        ) do
      {:number, sign <> whole <> fraction <> exponent}
    end
  end

  defp digits, do: string(?0..?9, min_length: 1, max_length: 25)

  defp exponent do
    map({member_of(["e", "E"]), member_of(["", "+", "-"]), digits()}, fn {e, sign, digits} ->
      e <> sign <> digits
    end)
  end

  # Few different characters, so that equal keys come often.
  defp short_text do
    map(
      list_of(member_of([?a, ?b, ?", ?\\, ?{, ?1, 0x0A, 0xE9, 0x202E, 0x1F600]), max_length: 3),
      &List.to_string/1
    )
  end

  defp json_tree do
    leaf = one_of([number(), map(short_text(), &{:string, &1}), member_of([true, false, nil])])

    tree(leaf, fn child ->
      one_of([
        map(list_of(child, max_length: 6), &{:array, &1}),
        map(list_of({short_text(), child}, max_length: 6), &{:object, &1})
      ])
    end)
  end

  # `style` is a list of integers: the forms of the strings and the white space.
  defp source({:number, text}, _style), do: text
  defp source({:string, text}, style), do: string_source(text, style)

  defp source({:array, items}, style),
    do: "[" <> Enum.map_join(items, "," <> space(style), &source(&1, turn(style))) <> "]"

  defp source({:object, entries}, style) do
    entries
    |> Enum.with_index()
    |> Enum.map_join(",", fn {{key, value}, index} ->
      key = string_source(key, turn(style, index))
      space(style) <> key <> space(style) <> ":" <> source(value, turn(style, index + 1))
    end)
    |> then(&("{" <> &1 <> "}"))
  end

  defp source(literal, _style), do: Jason.encode!(literal)

  defp string_source(text, [form | _]) when rem(form, 2) == 0, do: Jason.encode!(text)
  defp string_source(text, _style), do: Jason.encode!(text, escape: :unicode_safe)

  defp space([form | _]), do: Enum.at(["", " ", "\n", "\t \r\n"], rem(form, 4))

  defp turn(style, steps \\ 1) do
    {first, last} = Enum.split(style, rem(steps, length(style)))
    last ++ first
  end

  defp value({:number, text}), do: Jason.Fragment.new(text)
  defp value({:string, text}), do: text
  defp value({:array, items}), do: Enum.map(items, &value/1)

  # The first value of a key stays.
  defp value({:object, entries}),
    do: Enum.reduce(entries, %{}, fn {key, item}, map -> Map.put_new(map, key, value(item)) end)

  defp value(literal), do: literal

  defp duplicate?({:array, items}), do: Enum.any?(items, &duplicate?/1)

  defp duplicate?({:object, entries}) do
    keys = Enum.map(entries, &elem(&1, 0))
    Enum.uniq(keys) != keys or Enum.any?(entries, fn {_key, item} -> duplicate?(item) end)
  end

  defp duplicate?(_leaf), do: false

  property "criteria 1, 3 and 4: any tree gives the numbers of the source and the flag" do
    check all(
            tree <- json_tree(),
            style <- list_of(integer(0..7), length: 7),
            max_runs: 500
          ) do
      payload = source(tree, style)
      data = tree |> value() |> Jason.encode!(pretty: true) |> Display.sanitize(:payload)
      expected = if duplicate?(tree), do: duplicate(payload, data), else: plain(payload, data)

      assert Display.json(payload) == expected
    end
  end

  # --- criterion 5 --------------------------------------------------------------------------

  describe "criterion 5: the cost of a source of 65 536 bytes (control)" do
    # Measured before the change, for the worst of these sources: 4.1 million reductions,
    # 0.15 s to 0.25 s, and a heap limit of 96 MiB that is sufficient (80 MiB is not). The
    # limits here are about two times the reductions, and one step more of the heap.
    @max_reductions 9_000_000
    @max_heap_bytes 128 * 1_048_576
    @max_ms 2_000

    # As many copies of `unit` as fit, with a comma between them.
    defp fill(open, unit, close) do
      count = div(@max - byte_size(open <> close) + 1, byte_size(unit) + 1)
      open <> Enum.map_join(1..count, ",", fn _ -> unit end) <> close
    end

    # `{"0":1,"1":1, ...}`, with a different key in each entry.
    defp many_keys(count), do: "{" <> Enum.map_join(1..count, ",", &~s("#{&1}":1)) <> "}"

    defp worst_sources do
      open = String.duplicate("[", @max_depth - 1)
      close = String.duplicate("]", @max_depth - 1)

      [
        integers: fill("[", "1", "]"),
        exponents: fill("[", "1e5", "]"),
        fractions: fill("[", "0.1", "]"),
        digits: String.duplicate("7", @max),
        fraction_digits: "0." <> String.duplicate("7", @max - 2),
        deep_integers: fill(open, "1", close),
        deep_exponents: fill(open, "1e5", close),
        deep_arrays: fill(open, "[]", close),
        deep_objects: fill(open, ~s({"":1}), close),
        deep_duplicates: fill(open, ~s({"":1,"":1}), close),
        one_key: fill("{", ~s("":1), "}"),
        one_escaped_key: fill("{", ~S("\u0061":1), "}"),
        many_keys: many_keys(7_000),
        long_string: ~s("#{String.duplicate("a", @max - 2)}"),
        escapes: ~s("#{String.duplicate("\\u0000", 10_922)}"),
        sanitized: ~s("#{String.duplicate("\d", @max - 2)}")
      ]
    end

    # The result, the reductions and the time of one call in a new process with a heap limit.
    defp measure(payload) do
      parent = self()
      ref = make_ref()

      heap = %{
        size: div(@max_heap_bytes, :erlang.system_info(:wordsize)),
        kill: true,
        error_logger: false
      }

      {_pid, monitor} =
        :erlang.spawn_opt(
          fn ->
            before = reductions()
            {time, result} = :timer.tc(fn -> elem(Display.json(payload), 0) end)
            send(parent, {ref, result, reductions() - before, div(time, 1_000)})
          end,
          [:monitor, max_heap_size: heap]
        )

      receive do
        {:DOWN, ^monitor, :process, _pid, :normal} ->
          receive do: ({^ref, result, reductions, ms} -> {result, reductions, ms})

        {:DOWN, ^monitor, :process, _pid, reason} ->
          {reason, 0, 0}
      end
    end

    defp reductions, do: self() |> Process.info(:reductions) |> elem(1)

    test "stays in the range of the code before the change" do
      for {name, payload} <- worst_sources() do
        assert byte_size(payload) <= @max
        {result, reductions, ms} = measure(payload)

        assert result == :ok, "#{name}: #{inspect(result)}"
        assert reductions <= @max_reductions, "#{name}: #{reductions} reductions"
        assert ms <= @max_ms, "#{name}: #{ms} ms"
      end
    end
  end
end
