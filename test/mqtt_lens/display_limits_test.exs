defmodule MqttLens.DisplayLimitsTest do
  @moduledoc """
  Tests for the limits of the JSON view of `MqttLens.Display` (ml-5qk, criterion 4).

  Spec: features/web-security.md#rendering-untrusted-content-t5-t20.

  - JSON with 64 nested levels is shown. 65 levels give `:too_deep`.
  - Brackets inside JSON strings are not levels.
  - The source limit (65 536 bytes) gives `:too_large`.
  - The pretty output can be over 65 536 bytes when the source is not. Then the view shows
    the first 65 536 bytes with `cut: true`.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Display

  @max 65_536
  @max_depth 64

  # `depth` arrays, one in the other, with `inner` in the last one.
  defp arrays(depth, inner \\ ""),
    do: String.duplicate("[", depth) <> inner <> String.duplicate("]", depth)

  # `depth` objects, one in the other, with the value 1 in the last one.
  defp objects(depth),
    do: String.duplicate(~s({"a":), depth) <> "1" <> String.duplicate("}", depth)

  # The pretty form of `depth` arrays with one pretty value in the last one.
  defp pretty_arrays(depth, inner) do
    open = Enum.map_join(0..(depth - 1), &(String.duplicate("  ", &1) <> "[\n"))
    close = Enum.map_join((depth - 1)..0//-1, &("\n" <> String.duplicate("  ", &1) <> "]"))
    open <> String.duplicate("  ", depth) <> inner <> close
  end

  describe "depth limit" do
    test "64 nested arrays are shown in full" do
      payload = arrays(@max_depth, "1")
      expected = pretty_arrays(@max_depth, "1")

      assert Display.json(payload) ==
               {:ok, %{data: expected, size: byte_size(payload), cut: false}}
    end

    test "65 nested arrays give :too_deep" do
      assert Display.json(arrays(@max_depth + 1, "1")) == {:error, :too_deep}
    end

    test "an empty array or object is a level" do
      assert {:ok, %{cut: false}} = Display.json(arrays(@max_depth))
      assert Display.json(arrays(@max_depth + 1)) == {:error, :too_deep}
      assert {:ok, %{cut: false}} = Display.json(arrays(@max_depth - 1, "{}"))
      assert Display.json(arrays(@max_depth, "{}")) == {:error, :too_deep}
    end

    test "64 nested objects are shown, 65 give :too_deep" do
      assert {:ok, %{data: data, cut: false}} = Display.json(objects(@max_depth))
      assert length(String.split(data, ~s("a": ))) == @max_depth + 1
      assert Display.json(objects(@max_depth + 1)) == {:error, :too_deep}
    end

    test "arrays and objects count together" do
      # Two levels in each step.
      mixed = fn steps ->
        String.duplicate(~s([{"a":), steps) <> "1" <> String.duplicate("}]", steps)
      end

      assert {:ok, %{cut: false}} = Display.json(mixed.(32))
      assert Display.json("[" <> mixed.(32) <> "]") == {:error, :too_deep}
    end

    test "arrays and objects next to each other do not add levels" do
      payload = "[" <> Enum.map_join(1..200, ",", fn _ -> ~s([],{"a":[]}) end) <> "]"
      assert {:ok, %{cut: false}} = Display.json(payload)
    end

    test "a deep part after a flat part gives :too_deep" do
      payload = "[[],[]," <> arrays(@max_depth, "1") <> "]"
      assert Display.json(payload) == {:error, :too_deep}
    end
  end

  describe "brackets inside JSON strings" do
    test "do not count as levels in a value or in a key" do
      for char <- ["[", "{", "]", "}"] do
        text = String.duplicate(char, 100)

        assert {:ok, %{data: data, cut: false}} = Display.json(~s(["#{text}"]))
        assert data == ~s([\n  "#{text}"\n])

        assert {:ok, %{data: data, cut: false}} = Display.json(~s({"#{text}":1}))
        assert data == ~s({\n  "#{text}": 1\n})
      end
    end

    test "do not count at the limit: 64 levels are shown" do
      payload = arrays(@max_depth, ~s("[{[{"))
      expected = pretty_arrays(@max_depth, ~s("[{[{"))
      assert {:ok, %{data: ^expected, cut: false}} = Display.json(payload)
    end

    test "closing brackets in strings do not hide levels: 65 levels give :too_deep" do
      payload =
        String.duplicate(~s(["]}]}",), @max_depth + 1) <>
          "1" <> String.duplicate("]", @max_depth + 1)

      assert JSON.decode!(payload)
      assert Display.json(payload) == {:error, :too_deep}
    end

    test "do not count after an escaped quote" do
      text = ~S(\") <> String.duplicate("[", 100)
      assert {:ok, %{data: data, cut: false}} = Display.json(~s(["#{text}"]))
      assert data == ~s([\n  "#{text}"\n])
    end

    test "brackets count after a string that ends with an escaped backslash" do
      # The string is one backslash. The brackets after it are levels.
      string = ~S("\\")

      assert {:ok, %{cut: false}} =
               Display.json("[#{string}," <> arrays(@max_depth - 1, "1") <> "]")

      assert Display.json("[#{string}," <> arrays(@max_depth, "1") <> "]") ==
               {:error, :too_deep}
    end
  end

  describe "size limits" do
    test "a source below the limit with a pretty output above it gives cut: true" do
      # 20 000 numbers: 40 001 bytes in the source, 5 bytes for each in the pretty output.
      payload = "[" <> Enum.map_join(1..20_000, ",", fn _ -> "1" end) <> "]"
      assert byte_size(payload) == 40_001

      assert {:ok, %{data: data, size: 40_001, cut: true}} = Display.json(payload)
      assert data == binary_part("[\n" <> String.duplicate("  1,\n", 20_000), 0, @max)
    end

    test "a pretty output of exactly 65 536 bytes is not cut, one more byte is cut" do
      # The pretty form of ["x..."] has 8 more bytes than the text in the string.
      for {length, cut} <- [{@max - 8, false}, {@max - 7, true}] do
        text = String.duplicate("x", length)
        payload = ~s(["#{text}"])
        pretty = ~s([\n  "#{text}"\n])
        size = byte_size(payload)
        assert size <= @max

        assert {:ok, %{data: data, size: ^size, cut: ^cut}} = Display.json(payload)
        assert data == binary_part(pretty, 0, @max)
      end
    end

    test "a source of 65 536 bytes is shown, one more byte gives :too_large" do
      payload = fn size -> ~s("#{String.duplicate("x", size - 2)}") end

      assert {:ok, %{size: @max, cut: false}} = Display.json(payload.(@max))
      assert Display.json(payload.(@max + 1)) == {:error, :too_large}
    end

    test "a payload that the Store cut gives :too_large" do
      assert Display.json("[1]", truncated: true, size: 100_000) == {:error, :too_large}
    end
  end
end
