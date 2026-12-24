defmodule MqttLens.DisplayPropertyTest do
  @moduledoc """
  Property tests for `MqttLens.Display` (ml-dek.1, criteria 1, 5, 6, 7 and 8).

  Specs: features/web-security.md#rendering-untrusted-content-t5-t20,
  architecture/threat-model.md (T5, T20), architecture/testing.md (Property).

  The contract of the functions is in `MqttLens.DisplayTest`. Owner decision D1
  (2026-12-12): payload views keep LF and TAB; topic names (`sanitize/1`) escape them too.

  The module is not async: the atom test (criterion 8) counts the atoms of the whole VM,
  so no other test may run at the same time.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias MqttLens.Display

  @runs 1_000
  @max 65_536
  @reasons [:invalid_json, :not_text, :evicted, :too_large, :too_deep]

  # C0, DEL, C1 and Default_Ignorable_Code_Point of Unicode 18.0.0 (ml-mzu) up to U+FFFF.
  @escaped Enum.to_list(0x00..0x1F) ++
             [0x7F] ++
             Enum.to_list(0x80..0x9F) ++
             [0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5] ++
             Enum.to_list(0x180B..0x180F) ++
             Enum.to_list(0x200B..0x200F) ++
             Enum.to_list(0x202A..0x202E) ++
             Enum.to_list(0x2060..0x206F) ++
             [0x3164] ++
             Enum.to_list(0xFE00..0xFE0F) ++
             [0xFEFF, 0xFFA0] ++
             Enum.to_list(0xFFF0..0xFFF8)

  # Default_Ignorable_Code_Point above U+FFFF.
  defguardp is_ignorable_above_bmp(cp)
            when cp in 0x1BCA0..0x1BCA3 or cp in 0x1D173..0x1D17A or cp in 0xE0000..0xE0FFF

  defp escaped?(cp) when is_ignorable_above_bmp(cp), do: true
  defp escaped?(cp), do: cp in @escaped

  # Payload views keep LF and TAB (D1) and the variation selectors U+FE00 to U+FE0F (ml-mzu).
  defp kept?(cp, :payload), do: cp in [0x09, 0x0A] or cp in 0xFE00..0xFE0F
  defp kept?(_cp, :topic), do: false

  # Reference model of criterion 1, D1 and ml-mzu.
  defp reference(text, mode) do
    for <<cp::utf8 <- text>>, into: "" do
      if escaped?(cp) and not kept?(cp, mode),
        do: "⟨U+" <> String.pad_leading(Integer.to_string(cp, 16), 4, "0") <> "⟩",
        else: <<cp::utf8>>
    end
  end

  # No forbidden character in `out`.
  defp clean?(out, mode) do
    String.valid?(out) and
      out |> String.to_charlist() |> Enum.all?(&(not escaped?(&1) or kept?(&1, mode)))
  end

  defp code_point do
    one_of([
      integer(0x00..0x2FF),
      member_of(@escaped),
      integer(0x2000..0x2070),
      integer(0xE000..0xFFFD),
      # The ranges above U+FFFF, with the code points next to them.
      integer(0x1BC9F..0x1BCA4),
      integer(0x1D172..0x1D17B),
      integer(0xDFFF0..0xE1010),
      member_of([0xFEFE, 0xFEFF, 0x1F600, 0x10FFFF, 0x27E8, 0x27E9])
    ])
  end

  defp unicode_text, do: map(list_of(code_point()), &List.to_string/1)

  # Strings and map keys in a JSON tree: at most 50 code points. `check all` adds 1 to the
  # size on each run, so without this limit a late tree has many strings of up to 1 000 code
  # points (ml-dek.10: payloads of 4 MB, and the generator used almost all of the time).
  # The limit is only on the strings: the shape of the tree does not change.
  defp json_text, do: scale(unicode_text(), &min(&1, 50))

  # Any binary: random bytes, valid text, and text with a broken tail or a bad byte.
  defp any_payload do
    one_of([
      binary(),
      unicode_text(),
      map({unicode_text(), member_of([<<0xE6>>, <<0xE6, 0x97>>, <<0xF0, 0x9F, 0x98>>])}, fn
        {t, tail} -> t <> tail
      end),
      map({unicode_text(), binary(min_length: 1)}, fn {t, b} -> t <> b <> t end)
    ])
  end

  defp payload_views(payload, opts) do
    view = Display.view(payload, opts)

    [{:view, view}] ++
      for {name, result} <- [
            text: Display.text(payload, opts),
            json: Display.json(payload, opts),
            hex: Display.hex(payload, opts)
          ] do
        {name, result}
      end
  end

  describe "criterion 1: sanitize matches the reference model" do
    property "sanitize/1 escapes all listed characters, also LF and TAB" do
      check all(text <- unicode_text(), max_runs: @runs) do
        assert Display.sanitize(text) == reference(text, :topic)
      end
    end

    property "sanitize/2 with :payload keeps LF and TAB and escapes the others" do
      check all(text <- unicode_text(), max_runs: @runs) do
        assert Display.sanitize(text, :payload) == reference(text, :payload)
      end
    end
  end

  describe "criterion 5: hex view" do
    property "only 0-9, a-f, space and LF; the bytes come back" do
      check all(payload <- binary(), max_runs: @runs) do
        assert {:ok, %{data: data, cut: false}} = Display.hex(payload)
        assert data =~ ~r/\A[0-9a-f \n]*\z/
        refute data =~ ~r/[ \n]{2}|\A[ \n]|[ \n]\z/

        assert {:ok, ^payload} =
                 data |> String.replace([" ", "\n"], "") |> Base.decode16(case: :lower)
      end
    end
  end

  describe "criterion 6: cut" do
    property "text cut is at most 65 536 bytes and never splits a code point" do
      check all(
              shift <- integer(0..8),
              tail <- unicode_text(),
              extra <- member_of(["é", "日", "😀", "\u202E", "a"]),
              max_runs: 200
            ) do
        payload = String.duplicate("a", @max - shift) <> extra <> tail <> "zzzzzzzz"
        assert {:ok, %{data: data, size: size, cut: cut}} = Display.text(payload)

        assert size == byte_size(payload)
        assert cut == byte_size(payload) > @max
        assert String.valid?(data)

        # The longest prefix of the payload that is valid UTF-8 and at most @max bytes.
        prefix =
          Enum.find_value(0..3, fn back ->
            n = min(byte_size(payload), @max) - back
            p = binary_part(payload, 0, n)
            if String.valid?(p), do: p
          end)

        assert byte_size(prefix) <= @max
        assert data == reference(prefix, :payload)
      end
    end

    property "hex cut is at most 65 536 bytes of payload" do
      check all(extra <- integer(0..40), max_runs: 50) do
        payload = :binary.copy(<<0x5A>>, @max - 20 + extra)
        assert {:ok, %{data: data, size: size, cut: cut}} = Display.hex(payload)

        bytes = data |> String.replace([" ", "\n"], "") |> Base.decode16!(case: :lower)
        assert bytes == binary_part(payload, 0, min(byte_size(payload), @max))
        assert size == byte_size(payload)
        assert cut == byte_size(payload) > @max
      end
    end
  end

  describe "criterion 7: every view is safe for any binary" do
    property "all payload views give valid UTF-8 with no forbidden characters" do
      check all(
              payload <- any_payload(),
              truncated <- boolean(),
              max_runs: @runs
            ) do
        opts = [truncated: truncated]

        for {name, result} <- payload_views(payload, opts) do
          case {name, result} do
            {:view, %{kind: kind, format: format, data: data, size: size, cut: cut}} ->
              assert kind in [:text, :binary, :empty, :evicted]
              assert format in [:text, :hex, :none]
              assert is_binary(data)
              assert clean?(data, :payload), "view: #{inspect(data)}"
              assert size == byte_size(payload)
              assert is_boolean(cut)

              if format == :hex, do: assert(data =~ ~r/\A[0-9a-f \n]*\z/)

            {_, {:ok, %{data: data, size: size, cut: cut}}} ->
              assert is_binary(data)
              assert clean?(data, :payload), "#{name}: #{inspect(data)}"
              assert size == byte_size(payload)
              assert is_boolean(cut)

            {_, {:error, reason}} ->
              assert reason in @reasons, "#{name}: #{inspect(reason)}"
          end
        end
      end
    end

    property "kind is :binary exactly when the text view is refused" do
      check all(payload <- any_payload(), truncated <- boolean(), max_runs: @runs) do
        opts = [truncated: truncated]
        kind = Display.kind(payload, opts)

        case Display.text(payload, opts) do
          {:ok, _} -> assert kind in [:text, :empty]
          {:error, :not_text} -> assert kind == :binary
        end

        if kind == :binary, do: assert(%{format: :hex} = Display.view(payload, opts))
        if not truncated, do: assert(kind == :text == (payload != "" and String.valid?(payload)))
      end
    end

    property "JSON view of valid JSON text is safe" do
      check all(
              value <-
                tree(one_of([json_text(), integer(), boolean(), constant(nil)]), fn child ->
                  # Not map_of/2: it needs different keys, and json_text() gives few different
                  # keys at a small size (TooManyDuplicatesError, ml-ba4). Here equal keys are
                  # permitted: Map.new/1 keeps the last value.
                  one_of([list_of(child), map(list_of({json_text(), child}), &Map.new/1)])
                end),
              max_runs: @runs
            ) do
        payload = Jason.encode!(value)

        case Display.json(payload) do
          {:ok, %{data: data}} -> assert clean?(data, :payload), inspect(data)
          {:error, reason} -> assert reason in @reasons
        end
      end
    end

    property "sanitize/1 and sanitize/2 give clean valid UTF-8 for any binary" do
      check all(input <- any_payload(), max_runs: @runs) do
        assert clean?(Display.sanitize(input), :topic)
        assert clean?(Display.sanitize(input, :topic), :topic)
        assert clean?(Display.sanitize(input, :payload), :payload)
      end
    end
  end

  describe "criterion 8: no atoms from input" do
    defp run_all(payload) do
      for opts <- [[], [truncated: true, size: 1_000_000]] do
        _ = Display.kind(payload, opts)
        _ = Display.view(payload, opts)
        _ = Display.text(payload, opts)
        _ = Display.json(payload, opts)
        _ = Display.hex(payload, opts)
      end

      if is_binary(payload) do
        _ = Display.sanitize(payload)
        _ = Display.sanitize(payload, :topic)
        _ = Display.sanitize(payload, :payload)
      end

      :ok
    end

    defp random_input(i) do
      key = "k_#{i}_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      case rem(i, 5) do
        0 -> :crypto.strong_rand_bytes(:rand.uniform(200))
        1 -> ~s({") <> key <> ~s(":") <> key <> ~s(", "Elixir.) <> key <> ~s(":[1,true,null]})
        2 -> key
        3 -> "Elixir.MqttLens." <> key
        4 -> ~s([") <> key <> ~s(",{"nested_) <> key <> ~s(":{"x":1}}])
      end
    end

    test "the atom count is the same before and after 1 000 random inputs" do
      # Warm up: load all code that the views use.
      for p <- [nil, "", "a\n", <<0xFF>>, ~s({"a":[1]}), "[", random_input(1)], do: run_all(p)

      inputs = Enum.map(1..1_000, &random_input/1)
      before = :erlang.system_info(:atom_count)
      Enum.each(inputs, &run_all/1)
      after_count = :erlang.system_info(:atom_count)

      assert after_count == before
    end
  end
end
