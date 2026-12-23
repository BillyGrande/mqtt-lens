defmodule MqttLensWeb.XssCorpus do
  @moduledoc """
  The XSS corpus (ml-dek.7; architecture/testing.md, row "XSS corpus"): hostile topic names and
  payloads, each with the text that a user must see.

  The expected texts do not come from `MqttLens.Display`. They are written by hand from the
  escape rule of features/web-security.md, so a bug in `Display` cannot hide itself.

  All control, bidi and invisible characters are written as escapes, so this file has only
  visible characters.
  """

  # source: the hostile text. The other keys are what the user must see:
  #   topic: in a topic name (LF and TAB are escaped too)
  #   text:  in the text view of a payload
  #   json:  in a JSON string of a payload (JSON itself escapes `"`, `\` and C0)
  # A missing key means: the same as `source`.
  @strings [
    %{name: "script element", source: "<script>alert(1)</script>"},
    %{name: "img onerror", source: "<img src=x onerror=alert(1)>"},
    %{name: "javascript: URL", source: "javascript:alert(1)"},
    %{
      name: "link with a javascript: URL",
      source: ~S|<a href="javascript:alert(1)">x</a>|,
      json: ~S|<a href=\"javascript:alert(1)\">x</a>|
    },
    %{
      name: "double quote and svg onload",
      source: ~S|"><svg onload=alert(1)>|,
      json: ~S|\"><svg onload=alert(1)>|
    },
    %{name: "single quote and svg onload", source: "'><svg onload=alert(1)>"},
    %{
      name: "new attribute with no angle bracket",
      source: ~S|" onmouseover="alert(1)" x="|,
      json: ~S|\" onmouseover=\"alert(1)\" x=\"|
    },
    %{
      name: "end tags and iframe srcdoc",
      source: ~S|</pre></button></span></li><iframe srcdoc="<script>alert(1)</script>">|,
      json: ~S|</pre></button></span></li><iframe srcdoc=\"<script>alert(1)</script>\">|
    },
    %{name: "comment and CDATA", source: "--><!--><img src=x onerror=alert(1)><![CDATA["},
    %{
      name: "text that is escaped already",
      source: "&lt;script&gt;alert(1)&lt;/script&gt;&quot;"
    },
    %{
      name: "bidi override",
      source: "safe\u202Efdp.<b>exe",
      topic: "safe⟨U+202E⟩fdp.<b>exe",
      text: "safe⟨U+202E⟩fdp.<b>exe",
      json: "safe⟨U+202E⟩fdp.<b>exe"
    },
    %{
      name: "all bidi characters of the escape set",
      source: "\u200E\u200F\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069",
      topic:
        "⟨U+200E⟩⟨U+200F⟩⟨U+202A⟩⟨U+202B⟩⟨U+202C⟩⟨U+202D⟩⟨U+202E⟩⟨U+2066⟩⟨U+2067⟩⟨U+2068⟩⟨U+2069⟩",
      text:
        "⟨U+200E⟩⟨U+200F⟩⟨U+202A⟩⟨U+202B⟩⟨U+202C⟩⟨U+202D⟩⟨U+202E⟩⟨U+2066⟩⟨U+2067⟩⟨U+2068⟩⟨U+2069⟩",
      json:
        "⟨U+200E⟩⟨U+200F⟩⟨U+202A⟩⟨U+202B⟩⟨U+202C⟩⟨U+202D⟩⟨U+202E⟩⟨U+2066⟩⟨U+2067⟩⟨U+2068⟩⟨U+2069⟩"
    },
    %{
      name: "zero-width characters in a tag",
      source: "<scr\u200Bipt>te\u200Cst\u200D\uFEFF",
      topic: "<scr⟨U+200B⟩ipt>te⟨U+200C⟩st⟨U+200D⟩⟨U+FEFF⟩",
      text: "<scr⟨U+200B⟩ipt>te⟨U+200C⟩st⟨U+200D⟩⟨U+FEFF⟩",
      json: "<scr⟨U+200B⟩ipt>te⟨U+200C⟩st⟨U+200D⟩⟨U+FEFF⟩"
    },
    %{
      name: "C0 characters and DEL",
      source: "a\u0001\u0008\t\n\u000B\r\u001B[31m\u001F\u007F<b>z",
      topic: "a⟨U+0001⟩⟨U+0008⟩⟨U+0009⟩⟨U+000A⟩⟨U+000B⟩⟨U+000D⟩⟨U+001B⟩[31m⟨U+001F⟩⟨U+007F⟩<b>z",
      text: "a⟨U+0001⟩⟨U+0008⟩\t\n⟨U+000B⟩⟨U+000D⟩⟨U+001B⟩[31m⟨U+001F⟩⟨U+007F⟩<b>z",
      json: ~S|a\u0001\b\t\n\u000B\r\u001B[31m\u001F⟨U+007F⟩<b>z|
    },
    %{
      name: "C1 characters",
      source: "a\u0080\u0085\u009B31m\u009F<b>z",
      topic: "a⟨U+0080⟩⟨U+0085⟩⟨U+009B⟩31m⟨U+009F⟩<b>z",
      text: "a⟨U+0080⟩⟨U+0085⟩⟨U+009B⟩31m⟨U+009F⟩<b>z",
      json: "a⟨U+0080⟩⟨U+0085⟩⟨U+009B⟩31m⟨U+009F⟩<b>z"
    }
  ]

  @script "<script>alert(1)</script>"
  # The display limit of one view.
  @limit 65_536

  @doc "The hostile topic names: `%{name, source, shown}`. All are valid MQTT topic names."
  def topics,
    do: for(s <- @strings, do: %{name: s.name, source: s.source, shown: shown(s, :topic)})

  @doc """
  Hostile names that are not valid MQTT topic names (invalid UTF-8, U+0000, a wildcard).
  `Authz.visible?/2` is false for them, so they show in no place.
  """
  def invalid_topics do
    [
      "<img src=x onerror=alert(1)>" <> <<0xFF>>,
      <<0xC0, 0xAF>> <> "<svg onload=alert(1)>",
      "<svg onload=alert(1)>\u0000",
      "<svg onload=alert(1)>/#"
    ]
  end

  @doc """
  The hostile payloads: `%{name, source, text, json, cut, twin}`.

    * `text`: `{:text, shown}`, or `:hex` when the text view shows the hex view.
    * `json`: `{:json, shown}`, or `:error` when there is no JSON view.
    * `cut`: `true` when the text view and the hex view are cut.
    * `twin`: a harmless payload that gives the same elements in each view.
  """
  def payloads, do: string_payloads() ++ json_payloads() ++ other_payloads()

  defp string_payloads do
    for s <- @strings do
      payload(s.name, s.source, {:text, shown(s, :text)}, :error, "harmless")
    end
  end

  # Each string as a key and as a value of a JSON object.
  defp json_payloads do
    for s <- @strings do
      json = shown(s, :json)

      payload(
        "JSON with #{s.name}",
        Jason.encode!(%{s.source => [s.source]}),
        {:text, ~s|{"#{json}":["#{json}"]}|},
        {:json, ~s|{\n  "#{json}": [\n    "#{json}"\n  ]\n}|},
        ~s|{"k":["v"]}|
      )
    end
  end

  defp other_payloads do
    escaped = ~S|{"\u003cscript\u003e":"\u202e\u0022\u003e\u003csvg onload=alert(1)\u003e"}|
    big = "\u202E" <> String.duplicate(@script, 3_000)
    # 60 001 bytes of source. The pretty view is above the display limit.
    tags = List.duplicate(~S|"<b>"|, 10_000)
    pretty = "[\n" <> Enum.map_join(tags, ",\n", &("  " <> &1)) <> "\n]"

    [
      payload("U+0000 in a tag", "<scr\0ipt>", {:text, "<scr⟨U+0000⟩ipt>"}, :error, "harmless"),
      payload("invalid UTF-8", @script <> <<0xFF, 0xFE>>, :hex, :error, <<0xFF>>),
      payload(
        "invalid UTF-8 in JSON",
        ~s|{"k":"#{@script}| <> <<0xC0, 0xBC>> <> ~S|"}|,
        :hex,
        :error,
        <<0xFF>>
      ),
      payload(
        "JSON with unicode escapes",
        escaped,
        {:text, escaped},
        {:json, ~s|{\n  "<script>": "⟨U+202E⟩\\"><svg onload=alert(1)>"\n}|},
        ~S|{"k":"v"}|
      ),
      payload(
        "JSON with a view above 64 KiB",
        "[" <> Enum.join(tags, ",") <> "]",
        {:text, "[" <> Enum.join(tags, ",") <> "]"},
        {:json, binary_part(pretty, 0, @limit)},
        "[" <> Enum.map_join(tags, ",", fn _tag -> ~S|"abc"| end) <> "]"
      ),
      %{
        payload(
          "payload above 64 KiB",
          big,
          {:text, "⟨U+202E⟩" <> binary_part(big, 3, @limit - 3)},
          :error,
          String.duplicate("a", byte_size(big))
        )
        | cut: true
      }
    ]
  end

  defp payload(name, source, text, json, twin),
    do: %{name: name, source: source, text: text, json: json, cut: false, twin: twin}

  defp shown(string, key), do: Map.get(string, key, string.source)

  @doc "The hex view of a payload: lower case, 16 bytes in a line, at most 64 KiB of data."
  def hex(payload) do
    payload
    |> binary_part(0, min(byte_size(payload), @limit))
    |> Base.encode16(case: :lower)
    |> String.replace(~r/(..)(?=.)/, "\\1 ")
    |> String.replace(~r/((?:.. ){15}..) /, "\\1\n")
  end

  @doc "Matches each character that must never be in the page as text (LF and TAB are allowed)."
  def forbidden_char do
    ~r/[\x{00}-\x{08}\x{0B}-\x{1F}\x{7F}-\x{9F}\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}\x{FEFF}]/u
  end
end
