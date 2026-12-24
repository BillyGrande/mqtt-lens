defmodule MqttLens.DisplayTest do
  @moduledoc """
  Unit tests for `MqttLens.Display` (ml-dek.1, criteria 1 to 6).

  Specs: features/web-security.md#rendering-untrusted-content-t5-t20,
  architecture/threat-model.md (T5, T20), architecture/testing.md (Unit row).

  Owner decision D1 (2026-12-12) is binding:
  - Payload views keep LF (U+000A) and TAB (U+0009). They escape all other C0 (also CR),
    DEL, C1 and the listed bidi and invisible characters.
  - Topic names escape all of them, also LF and TAB.
  - The 64 KiB cut of text is at a UTF-8 code point boundary.
  - A payload that the Store cut (`truncated: true`) and that is valid UTF-8 except an
    incomplete last sequence counts as text.

  Contract that these tests fix (all functions are pure, no process, no atoms from input):

      sanitize(text)            :: binary   # topic rule: escape all, also LF and TAB
      sanitize(text, :topic)    :: binary   # same as sanitize/1
      sanitize(text, :payload)  :: binary   # payload rule: keep LF and TAB
      kind(payload, opts \\\\ [])  :: :text | :binary | :empty | :evicted
      view(payload, opts \\\\ [])  :: %{kind, format, data, size, cut}
      text(payload, opts \\\\ [])  :: {:ok, %{data, size, cut}} | {:error, reason}
      json(payload, opts \\\\ [])  :: {:ok, %{data, size, cut}} | {:error, reason}
      hex(payload, opts \\\\ [])   :: {:ok, %{data, size, cut}} | {:error, reason}

  `payload` is a binary or `nil` (evicted by the Store). `opts`:
  - `truncated:` boolean, default `false`. `true` when the Store cut the payload.
  - `size:` original size in bytes, default `byte_size(payload)` (0 for `nil`).

  In a result, `size` is the original size and `cut` is `true` when the Store cut the
  payload (`truncated: true`) or when Display cut it to 65 536 bytes. `format` of `view/2`
  is `:text` (sanitized text, payload rule), `:hex` or `:none`. The error reasons are
  fixed atoms from `@reasons`.

  Escape form: `⟨U+XXXX⟩` with 4 or more upper-case hex digits.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Display

  @max 65_536
  @reasons [:invalid_json, :not_text, :evicted, :too_large, :too_deep]

  # Characters that criterion 1 escapes.
  @c0 Enum.to_list(0x00..0x1F)
  @c1 Enum.to_list(0x80..0x9F)
  # ml-mzu made the set bigger. The full set is in `MqttLens.DisplayInvisibleTest`.
  @bidi [0x00AD, 0x061C] ++
          Enum.to_list(0x200B..0x200F) ++
          Enum.to_list(0x202A..0x202E) ++ Enum.to_list(0x2060..0x206F) ++ [0xFEFF]
  @all_escaped @c0 ++ [0x7F] ++ @c1 ++ @bidi

  defp esc(cp), do: "⟨U+" <> String.pad_leading(Integer.to_string(cp, 16), 4, "0") <> "⟩"

  describe "criterion 1: sanitize/1 (topic rule)" do
    test "escapes each C0 character, DEL, each C1 character and each bidi or invisible character" do
      for cp <- @all_escaped do
        assert Display.sanitize("a" <> <<cp::utf8>> <> "b") == "a" <> esc(cp) <> "b",
               "U+#{Integer.to_string(cp, 16)}"
      end
    end

    test "the escape has upper-case hex digits and at least 4 digits" do
      assert Display.sanitize(<<0x00>>) == "⟨U+0000⟩"
      assert Display.sanitize(<<0x1B>>) == "⟨U+001B⟩"
      assert Display.sanitize(<<0x7F>>) == "⟨U+007F⟩"
      assert Display.sanitize(<<0x9F::utf8>>) == "⟨U+009F⟩"
      assert Display.sanitize(<<0x202E::utf8>>) == "⟨U+202E⟩"
      assert Display.sanitize(<<0xFEFF::utf8>>) == "⟨U+FEFF⟩"
    end

    test "escapes LF and TAB in topic names (D1)" do
      assert Display.sanitize("a\nb") == "a⟨U+000A⟩b"
      assert Display.sanitize("a\tb") == "a⟨U+0009⟩b"
      assert Display.sanitize("a\r\nb") == "a⟨U+000D⟩⟨U+000A⟩b"
    end

    test "sanitize/2 with :topic is the same as sanitize/1" do
      s = "x\ny\tz\r" <> <<0x202E::utf8>> <> <<0x85::utf8>>
      assert Display.sanitize(s, :topic) == Display.sanitize(s)
    end

    test "other characters do not change" do
      for s <- [
            "",
            "plain/topic/+/#",
            "héllo wörld",
            "日本語",
            "😀 emoji",
            "<script>alert(1)</script>",
            "a & b \" ' `",
            "⟨U+202E⟩",
            <<0xA0::utf8, 0x2010::utf8, 0x2030::utf8, 0x2070::utf8, 0xFEFE::utf8, 0x10FFFF::utf8>>
          ] do
        assert Display.sanitize(s) == s, inspect(s)
      end
    end

    test "escapes every character of a mixed string" do
      s = "\u202Eevil" <> <<0x00, 0x7F>> <> "\u200B" <> "ok"

      assert Display.sanitize(s) ==
               "⟨U+202E⟩evil⟨U+0000⟩⟨U+007F⟩⟨U+200B⟩ok"
    end

    test "returns a plain binary, never safe HTML data" do
      out = Display.sanitize("<b>x</b>")
      assert is_binary(out)
      assert out == "<b>x</b>"
    end
  end

  describe "criterion 1: sanitize/2 (payload rule, D1)" do
    test "keeps LF in payload views" do
      assert Display.sanitize("line1\nline2\n", :payload) == "line1\nline2\n"
    end

    test "keeps TAB in payload views" do
      assert Display.sanitize("a\tb", :payload) == "a\tb"
    end

    test "escapes CR in payload views" do
      assert Display.sanitize("a\r\nb", :payload) == "a⟨U+000D⟩\nb"
    end

    test "escapes all other listed characters in payload views" do
      for cp <- @all_escaped -- [0x0A, 0x09] do
        assert Display.sanitize("a" <> <<cp::utf8>> <> "b", :payload) == "a" <> esc(cp) <> "b",
               "U+#{Integer.to_string(cp, 16)}"
      end
    end

    test "text view keeps LF and TAB and escapes CR" do
      assert {:ok, %{data: "a\tb\n⟨U+000D⟩c"}} = Display.text("a\tb\n\rc")
    end

    test "JSON view keeps the LF of the pretty-print" do
      assert {:ok, %{data: data}} = Display.json(~s({"a":1,"b":[1,2]}))
      assert data =~ "\n"
      refute data =~ "⟨U+000A⟩"
    end
  end

  describe "criterion 2: invalid UTF-8 gives the hex view" do
    test "view/2 gives the hex view for invalid UTF-8" do
      payload = <<"ab", 0xFF, 0xFE, "\u202E">>

      assert %{kind: :binary, format: :hex, data: data} = Display.view(payload)
      assert data == "61 62 ff fe e2 80 ae"
    end

    test "text/2 refuses invalid UTF-8 with a fixed reason" do
      assert Display.text(<<0xC3>>) == {:error, :not_text}
      assert Display.text(<<"ok", 0x80>>) == {:error, :not_text}
    end

    test "json/2 refuses invalid UTF-8 with a fixed reason" do
      assert Display.json(<<"{\"a\":\"", 0xFF, "\"}">>) == {:error, :not_text}
    end

    test "view/2 gives the sanitized text view for valid UTF-8" do
      assert %{kind: :text, format: :text, data: "x⟨U+202E⟩y\n"} =
               Display.view("x\u202Ey\n")
    end
  end

  describe "criterion 3: kind" do
    test "valid UTF-8 is :text" do
      assert Display.kind("hello") == :text
      assert Display.kind("日本語 😀") == :text
      assert Display.kind(<<0x00, 0x1B, 0x7F>>) == :text
    end

    test "other data is :binary" do
      assert Display.kind(<<0xFF>>) == :binary
      assert Display.kind(<<0xC0, 0x80>>) == :binary
      assert Display.kind(<<0xED, 0xA0, 0x80>>) == :binary
      assert Display.kind(<<"abc", 0xE6, 0x97>>) == :binary
    end

    test "nil (evicted) is :evicted" do
      assert Display.kind(nil) == :evicted
      assert Display.kind(nil, truncated: true) == :evicted
    end

    test "empty payload is :empty" do
      assert Display.kind("") == :empty
      assert Display.kind("", truncated: true) == :empty
    end

    test "D1: a Store-cut payload with only an incomplete last sequence is :text" do
      # U+65E5 is E6 97 A5; U+1F600 is F0 9F 98 80.
      assert Display.kind(<<"abc", 0xE6, 0x97>>, truncated: true) == :text
      assert Display.kind(<<"abc", 0xE6>>, truncated: true) == :text
      assert Display.kind(<<"abc", 0xF0, 0x9F, 0x98>>, truncated: true) == :text
      assert Display.kind(<<"é", 0xC3>>, truncated: true) == :text
    end

    test "D1: other invalid data stays :binary also when the Store cut it" do
      assert Display.kind(<<"abc", 0xFF>>, truncated: true) == :binary
      assert Display.kind(<<"a", 0xE6, 0x97, "b">>, truncated: true) == :binary
      assert Display.kind(<<0xFF, "abc", 0xE6>>, truncated: true) == :binary
      assert Display.kind(<<"abc", 0x80>>, truncated: true) == :binary
    end

    test "the kind values are a fixed set of atoms" do
      for p <- [nil, "", "a", <<0xFF>>, "true", "text", "binary", "nil", "Elixir.Foo"] do
        assert Display.kind(p) in [:text, :binary, :empty, :evicted]
      end
    end

    test "view/2 of nil has a fixed result" do
      assert %{kind: :evicted, format: :none, data: "", size: 0, cut: false} =
               Display.view(nil)

      assert %{kind: :evicted, format: :none, data: "", size: 300} =
               Display.view(nil, size: 300)
    end

    test "view/2 of an empty payload has a fixed result" do
      assert %{kind: :empty, format: :none, data: "", size: 0, cut: false} = Display.view("")
    end

    test "the other views of nil give {:error, :evicted}" do
      assert Display.text(nil) == {:error, :evicted}
      assert Display.json(nil) == {:error, :evicted}
      assert Display.hex(nil) == {:error, :evicted}
    end

    test "the other views of an empty payload" do
      assert {:ok, %{data: "", size: 0, cut: false}} = Display.text("")
      assert {:ok, %{data: "", size: 0, cut: false}} = Display.hex("")
      assert Display.json("") == {:error, :invalid_json}
    end

    test "D1: text view of a Store-cut payload drops the incomplete last sequence" do
      payload = <<"héllo", 0xE6, 0x97>>

      assert {:ok, %{data: "héllo", size: 300_000, cut: true}} =
               Display.text(payload, truncated: true, size: 300_000)

      assert %{kind: :text, format: :text, data: "héllo", size: 300_000, cut: true} =
               Display.view(payload, truncated: true, size: 300_000)
    end

    test "D1: the same payload without truncated is binary and shows as hex" do
      payload = <<"héllo", 0xE6, 0x97>>

      assert %{kind: :binary, format: :hex} = Display.view(payload)
      assert Display.text(payload) == {:error, :not_text}
    end
  end

  describe "criterion 4: JSON view" do
    test "pretty-prints with Jason after a decode with the JSON module" do
      payload = ~s({"b":[1,2,{"c":null}],"a":"x","t":true})
      expected = Jason.encode!(JSON.decode!(payload), pretty: true)

      assert {:ok, %{data: ^expected, size: size, cut: false}} = Display.json(payload)
      assert size == byte_size(payload)
    end

    test "sanitizes the pretty output" do
      assert {:ok, %{data: data}} = Display.json(~s({"x":"a\\u202Eb\\u200Bc"}))
      assert data =~ "a⟨U+202E⟩b⟨U+200B⟩c"
      refute data =~ "\u202E"
      refute data =~ "\u200B"
    end

    test "no control character of a JSON string comes out raw" do
      assert {:ok, %{data: data}} = Display.json(~s({"x":"a\\u0000b\\u001bc\\rd\\u0085e"}))
      refute data =~ <<0x00>>
      refute data =~ <<0x1B>>
      refute data =~ "\r"
      refute data =~ <<0x85::utf8>>
    end

    test "bad JSON gives {:error, :invalid_json} and does not raise" do
      for bad <- [
            "{",
            "}",
            "[1,2",
            ~s({"a":}),
            ~s({a:1}),
            "nul",
            "1 2",
            "[1,]",
            ~s({"a":1,}),
            "'x'",
            "NaN",
            "Infinity",
            "  ",
            "\"\\x\"",
            "\"\\ud800\"",
            "[1]garbage",
            "<script>",
            "\"abc"
          ] do
        assert Display.json(bad) == {:error, :invalid_json}, inspect(bad)
      end
    end

    @tag timeout: 20_000
    test "deep nesting does not raise and gives a bounded result" do
      for depth <- [1_000, 10_000, 30_000] do
        payload = String.duplicate("[", depth) <> String.duplicate("]", depth)

        case Display.json(payload) do
          {:ok, %{data: data}} ->
            assert is_binary(data)
            assert byte_size(data) <= @max

          {:error, reason} ->
            assert reason in @reasons
        end
      end
    end

    @tag timeout: 20_000
    test "deep object nesting does not raise" do
      depth = 10_000
      payload = String.duplicate(~s({"a":), depth) <> "1" <> String.duplicate("}", depth)

      case Display.json(payload) do
        {:ok, %{data: data}} -> assert byte_size(data) <= @max
        {:error, reason} -> assert reason in @reasons
      end
    end

    test "a big integer does not raise and keeps all digits" do
      digits = "1" <> String.duplicate("0", 2_000)
      assert {:ok, %{data: data}} = Display.json("[" <> digits <> "]")
      assert data =~ digits
    end

    test "big floats and exponents do not raise" do
      for payload <- ["1e400", "-1e400", "[1e999999]", "1.5e-400", "[123456789e123456789]"] do
        case Display.json(payload) do
          {:ok, %{data: data}} -> assert String.valid?(data)
          {:error, reason} -> assert reason in @reasons
        end
      end
    end

    test "duplicate keys do not raise and give one key" do
      assert {:ok, %{data: data}} = Display.json(~s({"a":1,"a":2}))
      assert length(String.split(data, ~s("a"))) == 2
    end

    test "a non-JSON text payload gives the fixed reason" do
      assert Display.json("hello world") == {:error, :invalid_json}
    end

    test "a big JSON payload over 64 KiB does not raise; the result is bounded" do
      payload = "[" <> Enum.map_join(1..20_000, ",", fn _ -> "1234" end) <> "]"
      assert byte_size(payload) > @max

      case Display.json(payload) do
        {:ok, %{data: data, size: size, cut: cut}} ->
          assert byte_size(data) <= @max
          assert String.valid?(data)
          assert size == byte_size(payload)
          assert cut == true

        {:error, reason} ->
          assert reason in @reasons
      end
    end

    test "a Store-cut JSON payload does not raise" do
      payload = ~s({"a":[1,2,3)

      case Display.json(payload, truncated: true, size: 1_000_000) do
        {:ok, %{cut: true, size: 1_000_000}} -> :ok
        {:error, reason} -> assert reason in @reasons
      end
    end
  end

  describe "criterion 5: hex view" do
    test "lower-case hex bytes, 16 bytes in a line, a space between bytes" do
      payload = :binary.list_to_bin(Enum.to_list(0..17))

      assert {:ok, %{data: data, size: 18, cut: false}} = Display.hex(payload)

      assert data ==
               "00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f\n" <>
                 "10 11"
    end

    test "exactly 16 bytes give one line with no LF" do
      assert {:ok, %{data: data}} = Display.hex(:binary.copy(<<0xAB>>, 16))
      assert data == String.trim(String.duplicate("ab ", 16))
    end

    test "32 bytes give two lines and no LF at the end" do
      assert {:ok, %{data: data}} = Display.hex(:binary.copy(<<0xFF>>, 32))
      line = String.trim(String.duplicate("ff ", 16))
      assert data == line <> "\n" <> line
    end

    test "valid UTF-8 can also show as hex" do
      assert {:ok, %{data: "e2 80 ae"}} = Display.hex("\u202E")
    end

    test "hex view cuts at 65 536 bytes and tells the original size" do
      payload = :binary.copy(<<0xFF>>, @max + 100)
      assert {:ok, %{data: data, size: size, cut: true}} = Display.hex(payload)

      assert size == @max + 100
      assert data |> String.replace([" ", "\n"], "") |> byte_size() == 2 * @max
    end
  end

  describe "criterion 6: cut" do
    test "a payload of exactly 65 536 bytes is not cut" do
      payload = String.duplicate("a", @max)
      assert {:ok, %{data: ^payload, size: @max, cut: false}} = Display.text(payload)
    end

    test "a payload of 65 537 bytes is cut to 65 536 bytes" do
      payload = String.duplicate("a", @max + 1)
      assert {:ok, %{data: data, size: size, cut: true}} = Display.text(payload)
      assert data == String.duplicate("a", @max)
      assert size == @max + 1
    end

    test "the cut does not split a 2-, 3- or 4-byte code point" do
      for {char, len} <- [{"é", 2}, {"日", 3}, {"😀", 4}],
          shift <- 1..(len - 1) do
        # The code point starts at byte @max - shift and ends after @max.
        payload = String.duplicate("a", @max - shift) <> char <> "zzz"
        assert {:ok, %{data: data, cut: true}} = Display.text(payload)

        assert data == String.duplicate("a", @max - shift),
               "#{inspect(char)} at #{@max - shift}"
      end
    end

    test "a code point that ends at byte 65 536 stays" do
      payload = String.duplicate("a", @max - 3) <> "日" <> "zzz"
      assert {:ok, %{data: data, cut: true}} = Display.text(payload)
      assert data == String.duplicate("a", @max - 3) <> "日"
    end

    test "the cut comes before sanitize: escapes do not count to the limit" do
      payload = String.duplicate(<<0x01>>, 10) <> String.duplicate("a", @max)
      assert {:ok, %{data: data, cut: true}} = Display.text(payload)

      assert data ==
               String.duplicate("⟨U+0001⟩", 10) <> String.duplicate("a", @max - 10)
    end

    test "view/2 of a big text payload is cut and tells the original size" do
      payload = String.duplicate("b", 100_000)

      assert %{kind: :text, format: :text, data: data, size: 100_000, cut: true} =
               Display.view(payload)

      assert byte_size(data) == @max
    end

    test "view/2 of a Store-cut payload tells cut and the original size" do
      assert %{size: 9_999, cut: true, data: "abc"} =
               Display.view("abc", truncated: true, size: 9_999)
    end

    test "size defaults to the payload size" do
      assert %{size: 3, cut: false} = Display.view("abc")
      assert {:ok, %{size: 2, cut: false}} = Display.hex(<<1, 2>>)
    end
  end
end
