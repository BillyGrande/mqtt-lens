defmodule MqttLens.DisplayRestTest do
  @moduledoc """
  Tests for the rest of `:unicode.characters_to_binary/1` in `MqttLens.Display` (ml-sma).

  Specs: features/web-security.md#rendering-untrusted-content-t5-t20,
  architecture/threat-model.md (T5, T17, T20).

  Cause of the bug: the BIF stops when its process has no reductions left, and continues
  later. It reads about 10 bytes for each reduction. If it stops inside a bad UTF-8 sequence,
  the third element of its result is a list, for example `[<<228, 46>>, <<73, 56>>]`, and not
  one binary. The stop position comes only from the bytes and the reductions that are left.

  Contract that these tests fix. `@doc false`, public only for these tests, no new option:

      utf8_prefix(result) :: {:ok, binary} | :error

  `result` is the full result of `:unicode.characters_to_binary/1`:
  - a binary: `{:ok, binary}`.
  - `{:error | :incomplete, prefix, rest}`: `{:ok, prefix}` if `rest` is only the start of one
    legal UTF-8 sequence, else `:error`. `rest` is chardata: a binary or a list of binaries.
    The shape of `rest` never changes the result.

  Display must use this function for each result of the BIF.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Display

  @max 65_536

  # The start of one legal sequence: the text before it stays text.
  @incomplete [
    <<0xC3>>,
    <<0xE0>>,
    <<0xE0, 0xA0>>,
    <<0xE6>>,
    <<0xE6, 0x97>>,
    <<0xED, 0x9F>>,
    <<0xF0>>,
    <<0xF0, 0x9F>>,
    <<0xF0, 0x9F, 0x98>>,
    <<0xF4, 0x8F, 0xBF>>
  ]

  # Not the start of a legal sequence, or more data after it. The first one is from ml-sma.
  @bad [
    <<228, 46, 73, 56, 207, 1, 2, 3>>,
    <<0xFF>>,
    <<0x80>>,
    <<0xC0, 0x80>>,
    <<0xE0, 0x80>>,
    <<0xED, 0xA0>>,
    <<0xF0, 0x80>>,
    <<0xF4, 0x90>>,
    <<0xF5, 0x80>>,
    <<0xE6, 0x41>>,
    <<0xF0, 0x9F, 0x41, 0x42>>,
    <<0xE6, 0x97, 0xE6, 0x97>>
  ]

  # The same bytes in different chardata shapes. None of them is a plain binary.
  defp list_shapes(bytes) do
    two_parts =
      for at <- 0..byte_size(bytes) do
        <<first::binary-size(^at), second::binary>> = bytes
        [first, second]
      end

    single = for <<byte <- bytes>>, do: <<byte>>

    [[bytes], single, [[], [single]]] ++
      two_parts ++
      Enum.map(two_parts, fn [first, second] -> [first | second] end)
  end

  # Runs `fun` in a new process that has used `used` more reductions of its 4 000. A new
  # process makes the stop position of the BIF the same in each run.
  defp with_used_reductions(used, fun) do
    Task.await(
      Task.async(fn ->
        :erlang.bump_reductions(used)

        try do
          fun.()
        rescue
          error -> {:raised, error.__struct__}
        end
      end)
    )
  end

  # The BIF can stop at each byte of `tail`: the 10 prefix lengths give each position in a
  # step of 10 bytes, and the range of reductions gives each step near the tail.
  defp wrong_results(tail, expected, fun) do
    for length <- 100..109,
        payload = String.duplicate("a", length) <> tail,
        used <- 3_000..4_000,
        result = with_used_reductions(used, fn -> fun.(payload) end),
        result != expected.(payload),
        do: {length, used, result}
  end

  describe "criterion 1: the shape of the rest does not change the result" do
    test "a rest that is a list and is an incomplete sequence gives the prefix" do
      for bytes <- @incomplete, tag <- [:incomplete, :error], rest <- list_shapes(bytes) do
        assert Display.utf8_prefix({tag, "abc", bytes}) == {:ok, "abc"}, inspect({tag, bytes})
        assert Display.utf8_prefix({tag, "abc", rest}) == {:ok, "abc"}, inspect({tag, rest})
      end
    end

    test "a rest that is a list and is bad data gives :error" do
      for bytes <- @bad, tag <- [:incomplete, :error], rest <- list_shapes(bytes) do
        assert Display.utf8_prefix({tag, "abc", bytes}) == :error, inspect({tag, bytes})
        assert Display.utf8_prefix({tag, "abc", rest}) == :error, inspect({tag, rest})
      end
    end

    test "the list of the crash report in ml-sma gives :error" do
      rest = [<<228, 46>>, <<73, 56, 207, 1, 2, 3>>]
      assert Display.utf8_prefix({:error, "", rest}) == :error
    end

    test "a binary result is valid text" do
      for text <- ["", "abc", "日本語 😀"] do
        assert Display.utf8_prefix(text) == {:ok, text}
      end
    end

    test "kind/2 of a cut payload agrees with utf8_prefix/1" do
      for bytes <- @incomplete do
        assert Display.kind("abc" <> bytes, truncated: true) == :text, inspect(bytes)
      end

      for bytes <- @bad do
        assert Display.kind("abc" <> bytes, truncated: true) == :binary, inspect(bytes)
      end
    end
  end

  describe "criterion 2: no raise for a cut payload that is not valid UTF-8" do
    @tail <<228, 46, 73, 56, 207, 1, 2, 3>>

    test "kind/2 at each stop position of the BIF" do
      assert [] == wrong_results(@tail, fn _ -> :binary end, &Display.kind(&1, truncated: true))
    end

    test "view/2 at each stop position of the BIF" do
      expected = fn payload ->
        {:ok, %{data: hex}} = Display.hex(payload)
        %{kind: :binary, format: :hex, data: hex, size: byte_size(payload), cut: true}
      end

      # The expected value is the same for all reductions of one payload.
      cache = Map.new(100..109, &{&1 + byte_size(@tail), expected.(prefixed(&1))})

      assert [] ==
               wrong_results(
                 @tail,
                 &Map.fetch!(cache, byte_size(&1)),
                 &Display.view(&1, truncated: true)
               )
    end

    test "text/2 at each stop position of the BIF" do
      expected = fn _ -> {:error, :not_text} end
      assert [] == wrong_results(@tail, expected, &Display.text(&1, truncated: true))
    end

    test "json/2 at each stop position of the BIF" do
      expected = fn _ -> {:error, :not_text} end
      assert [] == wrong_results(@tail, expected, &Display.json(&1, truncated: true))
    end

    test "an incomplete last sequence stays text at each stop position of the BIF" do
      expected = fn _ -> :text end

      assert [] ==
               wrong_results(<<0xF0, 0x9F, 0x98>>, expected, &Display.kind(&1, truncated: true))
    end

    test "the cut of a long text inside a code point does not raise" do
      for back <- 1..3, used <- 0..3_900//300 do
        prefix = String.duplicate("a", @max - back)

        result =
          with_used_reductions(used, fn -> Display.text(prefix <> "😀 more text") end)

        assert {:ok, %{data: ^prefix, cut: true}} = result
      end
    end

    defp prefixed(length), do: String.duplicate("a", length) <> @tail
  end
end
