defmodule MqttLens.Display do
  @moduledoc """
  Safe display values for topic names and payloads (T5, T20).

  All functions are pure and make no atoms from input. They return plain binaries, never
  HTML-safe data: HEEx escapes them later.

  Spec: features/web-security.md, "Escape rule and cut rule" (owner decision D1).
  """

  # The most payload data that one view shows.
  @max_bytes 65_536
  # JSON with more nested levels gets no pretty view: the indentation of each line grows
  # with the depth, so the output can be much bigger than the input.
  @max_depth 64
  @hex_line 16
  # Continuation bytes that can complete each legal start of a UTF-8 sequence.
  @completions [
    <<0x80>>,
    <<0x80, 0x80>>,
    <<0x80, 0x80, 0x80>>,
    <<0x90, 0x80, 0x80>>,
    <<0xA0, 0x80>>
  ]

  @type mode :: :topic | :payload
  @type kind :: :text | :binary | :empty | :evicted
  @type reason :: :invalid_json | :not_text | :evicted | :too_large | :too_deep
  @type shown :: %{
          required(:data) => binary(),
          required(:size) => non_neg_integer(),
          required(:cut) => boolean(),
          optional(:duplicate_keys) => true
        }
  @type result :: {:ok, shown()} | {:error, reason()}
  @type opts :: [truncated: boolean(), size: non_neg_integer()]

  defguardp is_control(cp) when cp <= 0x1F or cp in 0x7F..0x9F

  # The Unicode property Default_Ignorable_Code_Point (Unicode 18.0.0,
  # DerivedCoreProperties.txt): bidi controls, zero-width characters, fillers, variation
  # selectors and tag characters. The list has code points with no character yet, too.
  defguardp is_invisible(cp)
            when cp in [0x00AD, 0x034F, 0x061C, 0x3164, 0xFEFF, 0xFFA0] or
                   cp in 0x115F..0x1160 or cp in 0x17B4..0x17B5 or cp in 0x180B..0x180F or
                   cp in 0x200B..0x200F or cp in 0x202A..0x202E or cp in 0x2060..0x206F or
                   cp in 0xFE00..0xFE0F or cp in 0xFFF0..0xFFF8 or cp in 0x1BCA0..0x1BCA3 or
                   cp in 0x1D173..0x1D17A or cp in 0xE0000..0xE0FFF

  # The variation selectors that are part of usual emoji text.
  defguardp is_emoji_selector(cp) when cp in 0xFE00..0xFE0F

  @doc """
  Replaces each control, bidi and invisible character with `⟨U+XXXX⟩`.

  The invisible characters are all code points with the Unicode property
  Default_Ignorable_Code_Point. `:topic` (default) escapes all of them. `:payload` keeps LF,
  TAB and the variation selectors U+FE00 to U+FE0F. A byte that is not part of a UTF-8 code
  point shows as `⟨0xXX⟩`, so the result is always valid UTF-8.
  """
  @spec sanitize(binary(), mode()) :: binary()
  def sanitize(text, mode \\ :topic) when is_binary(text) and mode in [:topic, :payload] do
    text |> escape(mode, []) |> IO.iodata_to_binary()
  end

  @doc "The kind of a payload. `nil` is a payload that the Store evicted."
  @spec kind(binary() | nil, opts()) :: kind()
  def kind(payload, opts \\ []), do: payload |> classify(opts) |> elem(0)

  @doc "The default view: sanitized text for text, hex for binary data."
  @spec view(binary() | nil, opts()) :: %{
          kind: kind(),
          format: :text | :hex | :none,
          data: binary(),
          size: non_neg_integer(),
          cut: boolean()
        }
  def view(payload, opts \\ []) do
    {kind, text} = classify(payload, opts)

    {format, data} =
      case kind do
        :text -> {:text, text |> limit() |> sanitize(:payload)}
        :binary -> {:hex, hex_lines(payload)}
        _none -> {:none, ""}
      end

    payload |> shown(opts, data) |> Map.merge(%{kind: kind, format: format})
  end

  @doc "The text view."
  @spec text(binary() | nil, opts()) :: result()
  def text(payload, opts \\ []) do
    case classify(payload, opts) do
      {:evicted, _} -> {:error, :evicted}
      {:binary, _} -> {:error, :not_text}
      {_, text} -> {:ok, shown(payload, opts, text |> limit() |> sanitize(:payload))}
    end
  end

  @doc """
  The pretty-printed JSON view.

  A payload that the Store cut, or that is over #{@max_bytes} bytes, is not decoded
  (`:too_large`). More than #{@max_depth} nested levels give `:too_deep`.

  A number shows with the characters of the source. When an object has two equal keys, the
  view shows the first value and the result has `duplicate_keys: true`.
  """
  @spec json(binary() | nil, opts()) :: result()
  def json(payload, opts \\ []) do
    with {:ok, text} <- json_source(payload, opts),
         {:ok, value, duplicate?} <- decode(text) do
      {pretty, cut?} = pretty(value)
      data = pretty |> limit() |> sanitize(:payload)
      result = %{shown(payload, opts, data) | cut: cut?}
      {:ok, if(duplicate?, do: Map.put(result, :duplicate_keys, true), else: result)}
    end
  end

  @doc "The hex view: lower-case bytes, #{@hex_line} in a line."
  @spec hex(binary() | nil, opts()) :: result()
  def hex(payload, opts \\ [])
  def hex(nil, _opts), do: {:error, :evicted}
  def hex(payload, opts), do: {:ok, shown(payload, opts, hex_lines(payload))}

  # The kind and, for text, the whole valid UTF-8 text.
  defp classify(nil, _opts), do: {:evicted, ""}
  defp classify("", _opts), do: {:empty, ""}

  defp classify(payload, opts) do
    with false <- String.valid?(payload),
         true <- Keyword.get(opts, :truncated, false),
         {:ok, prefix} <- drop_incomplete_tail(payload) do
      {:text, prefix}
    else
      true -> {:text, payload}
      _invalid -> {:binary, ""}
    end
  end

  # Removes an incomplete last UTF-8 sequence. Any other invalid data is an error.
  defp drop_incomplete_tail(data), do: data |> :unicode.characters_to_binary() |> utf8_prefix()

  @doc false
  # The valid text of a result of :unicode.characters_to_binary/1. Public only for tests.
  @spec utf8_prefix(binary() | {:error | :incomplete, binary(), binary() | iolist()}) ::
          {:ok, binary()} | :error
  def utf8_prefix(text) when is_binary(text), do: {:ok, text}

  def utf8_prefix({_, prefix, rest}) do
    # The BIF gives the rest as a list if it stops and continues inside a bad sequence.
    rest = IO.iodata_to_binary(rest)

    # OTP reports some impossible sequences as incomplete too, so check the rest.
    if Enum.any?(@completions, &String.valid?(rest <> &1)), do: {:ok, prefix}, else: :error
  end

  # At most @max_bytes of valid UTF-8, cut at a code point boundary.
  defp limit(text) when byte_size(text) <= @max_bytes, do: text

  defp limit(text) do
    {:ok, prefix} = text |> binary_part(0, @max_bytes) |> drop_incomplete_tail()
    prefix
  end

  defp shown(payload, opts, data) do
    bytes = byte_size(payload || "")

    %{
      data: data,
      size: Keyword.get(opts, :size, bytes),
      cut: Keyword.get(opts, :truncated, false) or bytes > @max_bytes
    }
  end

  defp json_source(payload, opts) do
    case classify(payload, opts) do
      {:evicted, _} ->
        {:error, :evicted}

      {:binary, _} ->
        {:error, :not_text}

      {_, text} ->
        cond do
          Keyword.get(opts, :truncated, false) -> {:error, :too_large}
          byte_size(text) > @max_bytes -> {:error, :too_large}
          too_deep?(text, 0) -> {:error, :too_deep}
          true -> {:ok, text}
        end
    end
  end

  # The value and whether an object has two equal keys. The decoder does not give the
  # characters of a number. An integer is exact: Jason writes the same characters for its
  # value. Each other number (a fraction, an exponent, -0) is replaced in the text with a
  # marker, a float with the position of the number. So each float that the decoder sees is
  # a marker, and its callback gives the source characters.
  defp decode(text) do
    {marked, fragments, colons} = mark_numbers(text, "", [], 0, 0)
    fragments = fragments |> Enum.reverse() |> List.to_tuple()
    fragment = fn marker -> elem(fragments, marker |> Integer.parse() |> elem(0)) end

    # JSON.decode/1 refuses integers with more than 310 digits. The view must show all
    # digits, and the source is at most @max_bytes, so the conversion time stays small.
    case JSON.decode(marked, [], integer: &String.to_integer/1, float: fragment) do
      # Each colon outside of a string is one entry of the source.
      {value, _acc, ""} -> {:ok, value, colons > entries(value)}
      _error_or_trailing_data -> {:error, :invalid_json}
    end
  end

  # Replaces each number of the JSON grammar that is not exact with its marker, and counts
  # the colons. A marker has a space on each side: text that is not valid JSON stays not
  # valid.
  defp mark_numbers(<<>>, out, fragments, _count, colons), do: {out, fragments, colons}

  defp mark_numbers(<<?", rest::binary>>, out, fragments, count, colons) do
    after_string = skip_string(rest)
    string = binary_part(rest, 0, byte_size(rest) - byte_size(after_string))
    mark_numbers(after_string, <<out::binary, ?", string::binary>>, fragments, count, colons)
  end

  defp mark_numbers(<<char, rest::binary>> = text, out, fragments, count, colons)
       when char == ?- or char in ?0..?9 do
    case skip_number(text) do
      :error ->
        mark_numbers(rest, <<out::binary, char>>, fragments, count, colons)

      after_number ->
        literal = binary_part(text, 0, byte_size(text) - byte_size(after_number))

        if exact?(literal) do
          mark_numbers(after_number, <<out::binary, literal::binary>>, fragments, count, colons)
        else
          out = <<out::binary, ?\s, Integer.to_string(count)::binary, ".0 ">>
          # A copy, so that the fragment does not refer to the whole source.
          fragments = [Jason.Fragment.new(:binary.copy(literal)) | fragments]
          mark_numbers(after_number, out, fragments, count + 1, colons)
        end
    end
  end

  defp mark_numbers(<<?:, rest::binary>>, out, fragments, count, colons),
    do: mark_numbers(rest, <<out::binary, ?:>>, fragments, count, colons + 1)

  defp mark_numbers(<<char, rest::binary>>, out, fragments, count, colons),
    do: mark_numbers(rest, <<out::binary, char>>, fragments, count, colons)

  defp exact?("-0"), do: false
  defp exact?(literal), do: not String.contains?(literal, [".", "e", "E"])

  # The text after the number at the start, or :error when no number starts there.
  defp skip_number(<<?-, rest::binary>>), do: skip_integer(rest)
  defp skip_number(text), do: skip_integer(text)

  defp skip_integer(<<?0, rest::binary>>), do: skip_fraction(rest)

  defp skip_integer(<<digit, rest::binary>>) when digit in ?1..?9,
    do: rest |> skip_digits() |> skip_fraction()

  defp skip_integer(_text), do: :error

  defp skip_fraction(<<?., digit, rest::binary>>) when digit in ?0..?9,
    do: rest |> skip_digits() |> skip_exponent()

  defp skip_fraction(text), do: skip_exponent(text)

  defp skip_exponent(<<e, sign, digit, rest::binary>>)
       when e in ~c"eE" and sign in ~c"+-" and digit in ?0..?9,
       do: skip_digits(rest)

  defp skip_exponent(<<e, digit, rest::binary>>) when e in ~c"eE" and digit in ?0..?9,
    do: skip_digits(rest)

  defp skip_exponent(text), do: text

  defp skip_digits(<<digit, rest::binary>>) when digit in ?0..?9, do: skip_digits(rest)
  defp skip_digits(text), do: text

  # The entries of all objects of a decoded value.
  defp entries(%Jason.Fragment{}), do: 0

  defp entries(%{} = object),
    do: :maps.fold(fn _key, value, sum -> sum + entries(value) end, map_size(object), object)

  defp entries([item | rest]), do: entries(item) + entries(rest)
  defp entries(_leaf), do: 0

  # The pretty form of Jason, and whether it is longer than @max_bytes. The full form of a
  # deep value can be much bigger than its source, so it is made in steps and stops after the
  # first step over the limit.
  defp pretty(value) do
    {print(value, "\n", ""), false}
  catch
    {:full, out} -> {out, true}
  end

  # `line` is the line break and the indentation of the value.
  defp print([first | rest], line, out) do
    inner = line <> "  "
    out = print(first, inner, add(out, "[" <> inner))
    out = Enum.reduce(rest, out, &print(&1, inner, add(&2, "," <> inner)))
    add(out, line <> "]")
  end

  # A number marker is a struct and goes to the last clause.
  defp print(%{} = object, line, out)
       when not is_struct(object) and map_size(object) > 0 do
    inner = line <> "  "
    [first | rest] = Map.to_list(object)
    out = print_entry(first, inner, add(out, "{" <> inner))
    out = Enum.reduce(rest, out, &print_entry(&1, inner, add(&2, "," <> inner)))
    add(out, line <> "}")
  end

  defp print(leaf, _line, out), do: add(out, Jason.encode!(leaf))

  defp print_entry({key, value}, line, out),
    do: print(value, line, add(out, Jason.encode!(key) <> ": "))

  defp add(out, part) do
    out = <<out::binary, part::binary>>
    if byte_size(out) > @max_bytes, do: throw({:full, out}), else: out
  end

  # Counts the open brackets outside of strings, before the decoder sees the text.
  defp too_deep?(_text, depth) when depth > @max_depth, do: true
  defp too_deep?("", _depth), do: false
  defp too_deep?(<<?", rest::binary>>, depth), do: rest |> skip_string() |> too_deep?(depth)

  defp too_deep?(<<char, rest::binary>>, depth) when char in [?[, ?{],
    do: too_deep?(rest, depth + 1)

  defp too_deep?(<<char, rest::binary>>, depth) when char in [?], ?}],
    do: too_deep?(rest, depth - 1)

  defp too_deep?(<<_char, rest::binary>>, depth), do: too_deep?(rest, depth)

  # The text after the closing quote of a string.
  defp skip_string(<<?\\, _escaped, rest::binary>>), do: skip_string(rest)
  defp skip_string(<<?", rest::binary>>), do: rest
  defp skip_string(<<_char, rest::binary>>), do: skip_string(rest)
  defp skip_string(""), do: ""

  defp escape(<<>>, _mode, acc), do: Enum.reverse(acc)

  defp escape(<<cp::utf8, rest::binary>>, mode, acc),
    do: escape(rest, mode, [char(cp, mode) | acc])

  defp escape(<<byte, rest::binary>>, mode, acc),
    do: escape(rest, mode, [["⟨0x", hex_digits(byte, 2), "⟩"] | acc])

  defp char(cp, :payload) when cp in [?\t, ?\n], do: cp
  defp char(cp, :payload) when is_emoji_selector(cp), do: <<cp::utf8>>

  defp char(cp, _mode) when is_control(cp) or is_invisible(cp),
    do: ["⟨U+", hex_digits(cp, 4), "⟩"]

  defp char(cp, _mode), do: <<cp::utf8>>

  defp hex_digits(number, width),
    do: number |> Integer.to_string(16) |> String.pad_leading(width, "0")

  defp hex_lines(payload) do
    payload
    |> binary_part(0, min(byte_size(payload), @max_bytes))
    |> :binary.bin_to_list()
    |> Enum.chunk_every(@hex_line)
    |> Enum.map_intersperse("\n", &hex_line/1)
    |> IO.iodata_to_binary()
  end

  defp hex_line(bytes),
    do: Enum.map_intersperse(bytes, " ", &Base.encode16(<<&1>>, case: :lower))
end
