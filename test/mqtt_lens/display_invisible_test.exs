defmodule MqttLens.DisplayInvisibleTest do
  @moduledoc """
  The escape of invisible characters in `MqttLens.Display` (ml-mzu, criteria 1, 2 and 4).

  Specs: features/web-security.md#rendering-untrusted-content-t5-t20,
  architecture/threat-model.md (T5, T20).

  ## The rule

    * Topic names (`sanitize/1`): each code point with the Unicode property
      `Default_Ignorable_Code_Point` shows as `⟨U+XXXX⟩`, in addition to C0, DEL and C1.
    * Payload views (`sanitize/2` with `:payload`, `view/2`, `text/2`, `json/2`): the same set,
      but LF, TAB and the variation selectors U+FE00 to U+FE0F stay as they are. The
      variation selectors U+E0100 to U+E01EF do not stay.
    * All other characters stay as they are.

  ## The source of the list

  `DerivedCoreProperties.txt` of Unicode 18.0.0, property `Default_Ignorable_Code_Point`
  (4 174 code points). The list has code points with no character yet, for example U+2065. It
  is a copy, so the test needs no network and does not depend on `MqttLens.Display`.

  All invisible characters are written as escapes, so this file has only visible characters.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Display

  @max 65_536

  # Unicode 18.0.0, Default_Ignorable_Code_Point. Adjacent ranges of the file are joined.
  @ignorable_ranges [
    0x00AD..0x00AD,
    0x034F..0x034F,
    0x061C..0x061C,
    0x115F..0x1160,
    0x17B4..0x17B5,
    0x180B..0x180F,
    0x200B..0x200F,
    0x202A..0x202E,
    0x2060..0x206F,
    0x3164..0x3164,
    0xFE00..0xFE0F,
    0xFEFF..0xFEFF,
    0xFFA0..0xFFA0,
    0xFFF0..0xFFF8,
    0x1BCA0..0x1BCA3,
    0x1D173..0x1D17A,
    0xE0000..0xE0FFF
  ]
  @controls [0x00..0x1F, 0x7F..0x9F]
  @kept_in_payload [0x09, 0x0A] ++ Enum.to_list(0xFE00..0xFE0F)

  # Usual text. It has no invisible character.
  @usual [
    accents: "Crème brûlée, Ærøskøbing, Łódź, ñandú",
    combining_accents: "Cre\u0300me bru\u0302le\u0301e",
    greek: "Θερμοκρασία: 21,5 °C, ΐ ΰ",
    cyrillic: "Температура",
    hebrew: "טמפרטורה",
    arabic: "درجة الحرارة",
    arabic_with_vowels: "مَرْحَبًا",
    hindi: "तापमान",
    thai: "อุณหภูมิห้องน้ำ",
    chinese: "温度传感器",
    japanese: "温度センサー、ｶﾞ",
    korean: "온도 센서",
    emoji: "😀 🌡 🔥 ✅ 🏠",
    emoji_with_skin_tone: "👍🏽",
    flag: "🇬🇷",
    symbols: "a\u00A0b € ½ → ≤ “x” … ⟨U+061C⟩"
  ]

  defp code_points(ranges), do: Enum.flat_map(ranges, &Enum.to_list/1)
  defp ignorable, do: code_points(@ignorable_ranges)

  defp hex(cp), do: cp |> Integer.to_string(16) |> String.pad_leading(4, "0")
  defp esc(cp), do: "⟨U+" <> hex(cp) <> "⟩"

  # Fails with the number of the wrong code points and the first ones, not with all of them.
  defp assert_none(wrong, text) do
    first = wrong |> Enum.take(20) |> Enum.map_join(" ", &hex/1)
    assert wrong == [], "#{length(wrong)} code points #{text}. The first ones: #{first}"
  rescue
    # The default report of `==` has the full list.
    error in ExUnit.AssertionError -> flunk(error.message)
  end

  defp not_escaped(code_points, mode) do
    Enum.reject(code_points, &(Display.sanitize("a#{<<&1::utf8>>}b", mode) == "a#{esc(&1)}b"))
  end

  defp changed(code_points, mode) do
    Enum.reject(
      code_points,
      &(Display.sanitize("a#{<<&1::utf8>>}b", mode) == "a#{<<&1::utf8>>}b")
    )
  end

  test "the list of the test has the 4 174 code points of the Unicode file" do
    assert length(ignorable()) == 4_174
    assert ignorable() == ignorable() |> Enum.sort() |> Enum.uniq()
  end

  describe "criterion 1: a topic name" do
    test "shows each Default_Ignorable_Code_Point as an escape" do
      ignorable() |> not_escaped(:topic) |> assert_none("are not escaped in a topic name")
    end

    test "shows the characters of the task as an escape" do
      assert Display.sanitize("a\u061Cb\u2060c\u00ADd") == "a⟨U+061C⟩b⟨U+2060⟩c⟨U+00AD⟩d"
      # Variation selectors of the two blocks and of Mongolian.
      assert Display.sanitize("a\uFE00\uFE0F") == "a⟨U+FE00⟩⟨U+FE0F⟩"
      assert Display.sanitize("a\u{E0100}\u{E01EF}") == "a⟨U+E0100⟩⟨U+E01EF⟩"
      assert Display.sanitize("a\u180B\u180F") == "a⟨U+180B⟩⟨U+180F⟩"
      # Tag characters: a hidden "A" and the end tag.
      assert Display.sanitize("a\u{E0001}\u{E0041}\u{E007F}") == "a⟨U+E0001⟩⟨U+E0041⟩⟨U+E007F⟩"
      # Fillers: letters with no visible form.
      assert Display.sanitize("\u3164\uFFA0\u115F\u1160") == "⟨U+3164⟩⟨U+FFA0⟩⟨U+115F⟩⟨U+1160⟩"
    end

    test "shows the characters of the old escape set as an escape" do
      @controls |> code_points() |> not_escaped(:topic) |> assert_none("are not escaped")
    end

    test "looks different from the same name with no invisible character (T20)" do
      hidden = MapSet.new(ignorable())

      # What a user sees: the shown text with no invisible character.
      same =
        Enum.filter(ignorable(), fn cp ->
          shown = Display.sanitize("site#{<<cp::utf8>>}/temp")
          seen = shown |> String.to_charlist() |> Enum.reject(&MapSet.member?(hidden, &1))
          List.to_string(seen) == "site/temp"
        end)

      assert_none(same, "make a name that looks like the plain name")
    end

    test "sanitize/2 with :topic is the same as sanitize/1" do
      text = "a" <> List.to_string(ignorable()) <> "b"
      assert Display.sanitize(text, :topic) == Display.sanitize(text)
    end
  end

  describe "criterion 2: a payload view" do
    test "shows each Default_Ignorable_Code_Point but U+FE00 to U+FE0F as an escape" do
      (ignorable() -- @kept_in_payload)
      |> not_escaped(:payload)
      |> assert_none("are not escaped in a payload view")
    end

    test "keeps the variation selectors U+FE00 to U+FE0F" do
      0xFE00..0xFE0F |> changed(:payload) |> assert_none("do not stay in a payload view")
    end

    test "escapes the variation selectors above U+FFFF" do
      assert Display.sanitize("a\u{E0100}\u{E01EF}", :payload) == "a⟨U+E0100⟩⟨U+E01EF⟩"
    end

    test "keeps LF and TAB, and escapes the other control characters" do
      assert Display.sanitize("a\tb\nc", :payload) == "a\tb\nc"

      (code_points(@controls) -- @kept_in_payload)
      |> not_escaped(:payload)
      |> assert_none("are not escaped in a payload view")
    end

    test "text/2 and view/2 use the rule" do
      payload = "a\u061Cb\u2060c\u00ADd\u{E0041}\n\tI \u2764\uFE0F 1\uFE0F\u20E3"
      shown = "a⟨U+061C⟩b⟨U+2060⟩c⟨U+00AD⟩d⟨U+E0041⟩\n\tI \u2764\uFE0F 1\uFE0F\u20E3"

      assert {:ok, %{data: ^shown}} = Display.text(payload)
      assert %{kind: :text, format: :text, data: ^shown} = Display.view(payload)
      assert {:ok, %{data: ^shown, cut: true}} = Display.text(payload, truncated: true)
    end

    test "json/2 uses the rule in keys and values, for raw characters and JSON escapes" do
      shown = ~s({\n  "k⟨U+2060⟩": "⟨U+061C⟩⟨U+E0041⟩⟨U+00AD⟩\u2764\uFE0F"\n})

      characters = ~s({"k\u2060":"\u061C\u{E0041}\u00AD\u2764\uFE0F"})
      assert {:ok, %{data: ^shown}} = Display.json(characters)

      escapes = ~S({"k\u2060":"\u061c\udb40\udc41\u00ad\u2764\ufe0f"})
      assert {:ok, %{data: ^shown}} = Display.json(escapes)
    end

    test "hex/2 still shows the bytes" do
      assert {:ok, %{data: "61 d8 9c e2 81 a0 c2 ad"}} = Display.hex("a\u061C\u2060\u00AD")
    end
  end

  describe "criterion 4: usual text" do
    for {name, text} <- @usual do
      test "#{name}: does not change in a topic name and in a payload view" do
        text = unquote(text)
        assert Display.sanitize(text) == text
        assert Display.sanitize(text, :payload) == text
        assert {:ok, %{data: ^text}} = Display.text(text)
      end
    end

    test "each code point that is not in the escape set does not change" do
      escaped = MapSet.new(code_points(@controls) ++ ignorable())
      # U+D800 to U+DFFF are not characters: UTF-8 cannot have them.
      all = Enum.concat(0x0000..0xD7FF, 0xE000..0x10FFFF)
      others = Enum.reject(all, &MapSet.member?(escaped, &1))
      text = List.to_string(others)

      for mode <- [:topic, :payload] do
        # One call for all. The slow search for the wrong code points is only for the report.
        same? = Display.sanitize(text, mode) == text
        unless same?, do: others |> changed(mode) |> assert_none("change in mode #{mode}")
        assert same?
      end
    end
  end

  describe "criterion 4: the work for a payload of the maximum size" do
    # The work is the reductions (the work counter of the VM) for each code point. It does not
    # depend on the load of the machine, as a time does. Before this task: about 4 for a
    # character that stays, and 40 to 52 for a character that is escaped. The limits are 10
    # times these values. A search in a list of all code points is above the first limit.
    @keep_limit 40
    @escape_limit 520

    # In a new process, so that the garbage of the test does not count.
    defp work(text, mode) do
      Task.await(
        Task.async(fn ->
          {:reductions, before} = Process.info(self(), :reductions)
          _ = Display.sanitize(text, mode)
          {:reductions, later} = Process.info(self(), :reductions)
          (later - before) / length(String.to_charlist(text))
        end)
      )
    end

    defp fill(text), do: String.duplicate(text, div(@max, byte_size(text)))

    for {name, text, limit} <- [
          {"ASCII", "a", @keep_limit},
          {"Arabic", "درجة", @keep_limit},
          {"CJK", "温度", @keep_limit},
          {"emoji", "😀", @keep_limit},
          {"invisible characters", "\u061C\u2060\u00AD", @escape_limit},
          {"tag characters", "\u{E0041}", @escape_limit}
        ] do
      test "stays of the same order: #{name}" do
        for mode <- [:topic, :payload] do
          work = unquote(text) |> fill() |> work(mode)
          assert work <= unquote(limit), "#{mode}: #{work} reductions for each code point"
        end
      end
    end
  end
end

defmodule MqttLensWeb.DisplayInvisibleLiveTest do
  @moduledoc """
  Invisible characters in the views of `MqttLensWeb.TopicsLive` (ml-mzu, criteria 2 and 3).

  Specs: features/web-security.md#rendering-untrusted-content-t5-t20,
  architecture/threat-model.md (T20).

  Only the shown text has the escapes. The attributes that send a path back to the server, the
  value of the filter field and the events have the real name.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  # The same name for a user who cannot see U+061C, U+2060, U+00AD, U+FE0F and U+E0041.
  @plain "site/temp"
  @hostile "si\u061Cte\u2060/te\u00ADmp\uFE0F\u{E0041}"
  @hostile_node "si\u061Cte\u2060"
  @shown_node "si⟨U+061C⟩te⟨U+2060⟩"
  @shown_leaf "te⟨U+00AD⟩mp⟨U+FE0F⟩⟨U+E0041⟩"
  @shown @shown_node <> "/" <> @shown_leaf

  # Default_Ignorable_Code_Point: the characters that these tests use.
  @invisible ~r/[\x{AD}\x{61C}\x{2060}\x{FE0F}\x{E0041}]/u

  setup do
    put_test_env(LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    # The tree changes only at mount and after an event.
    put_test_env(TopicsLive, tree_interval_ms: 60_000)
    start_test_sessions(max_per_sub: 1_000)
    start_test_store()
    :ok
  end

  defp put_test_env(key, value) do
    original = Application.fetch_env(:mqtt_lens, key)
    Application.put_env(:mqtt_lens, key, value)

    on_exit(fn ->
      case original do
        {:ok, old} -> Application.put_env(:mqtt_lens, key, old)
        :error -> Application.delete_env(:mqtt_lens, key)
      end
    end)
  end

  defp new_conn, do: logged_in_conn(create_session!(%{scope: scope(["#"])}))

  defp open do
    {:ok, view, _html} = live(new_conn(), "/")
    view
  end

  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp expand(view, node), do: render_click(view, "expand_node", %{"node" => node})
  defp set_view(view, name), do: render_click(view, "set_view", %{"view" => name})
  defp set_filter(view, filter), do: render_submit(view, "set_filter", %{"filter" => filter})

  # Stores one message for each topic and broadcasts them in one batch.
  defp batch(view, messages) do
    items = for {topic, payload} <- messages, do: {topic, put_message!(topic, payload).seq}
    message = {:mqtt_lens, :batch, items}
    :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp values(html, selector, name), do: html |> query(selector) |> LazyHTML.attribute(name)

  defp texts(html, selector),
    do: html |> query(selector) |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

  defp levels(html), do: texts(html, "#topic-tree [data-tree-level]")

  defp assert_no_raw_text(html) do
    for text <- texts(html, ".topics-page"), do: refute(text =~ @invisible, inspect(text))
  end

  describe "criterion 3: a topic name with invisible characters" do
    test "shows the escapes in the tree, the detail and the message list" do
      put_message!(@hostile, "one")

      static = new_conn() |> get("/") |> html_response(200)
      assert levels(static) == [@shown_node]
      assert_no_raw_text(static)

      view = open()
      expanded = expand(view, @hostile_node)
      assert levels(expanded) == [@shown_node, @shown_leaf]
      assert_no_raw_text(expanded)

      selected = select(view, @hostile)
      assert texts(selected, "#detail-topic") == [@shown]
      assert_no_raw_text(selected)

      after_batch = batch(view, [{@hostile, "two"}])
      assert texts(after_batch, "#message-list [data-message-topic]") == [@shown]
      assert texts(after_batch, "#detail-topic") == [@shown]
      assert texts(after_batch, "#detail-payload") == ["two"]
      assert_no_raw_text(after_batch)
    end

    test "looks different from the plain name in each place (T20)" do
      for topic <- [@plain, @hostile], do: put_message!(topic, "x")
      view = open()

      assert Enum.sort(levels(render(view))) == Enum.sort(["site", @shown_node])

      list = batch(view, [{@plain, "x"}, {@hostile, "x"}])
      shown = texts(list, "#message-list [data-message-topic]")
      assert Enum.sort(shown) == Enum.sort([@plain, @shown])
    end

    test "stays the real name in the attributes and in the events" do
      put_message!(@plain, "of the plain topic")
      put_message!(@hostile, "of the hostile topic")
      view = open()

      html = expand(view, @hostile_node)
      topics = values(html, "#topic-tree [phx-click='select_topic']", "phx-value-topic")
      assert topics == [@hostile]
      assert @hostile_node in values(html, "#topic-tree [data-tree-node]", "data-tree-node")

      assert texts(select(view, @hostile), "#detail-payload") == ["of the hostile topic"]
      assert texts(select(view, @plain), "#detail-payload") == ["of the plain topic"]

      # The escaped text is not a name of a topic.
      assert texts(select(view, @shown), "#topic-not-found") == ["Topic not found."]
    end
  end

  describe "criterion 3: a filter with invisible characters" do
    test "has the real characters: it finds the topic, and the field keeps its value" do
      for topic <- [@plain, @hostile], do: put_message!(topic, "x")
      view = open()

      for filter <- [@hostile, @hostile_node <> "/#"] do
        html = set_filter(view, filter)
        assert texts(html, "#filter-error") == []
        assert values(html, "#filter-form input[name='filter']", "value") == [filter]
        assert values(html, "#topic-tree [data-tree-node]", "data-tree-node") == [@hostile_node]
        assert levels(html) == [@shown_node]
      end

      # A filter with the plain name does not find the hostile topic.
      assert levels(set_filter(view, "site/#")) == ["site"]

      # The escaped text is not the name. It has a "+" inside a level, so the server refuses
      # the filter and keeps the filter before it.
      html = set_filter(view, @shown_node <> "/#")
      assert [error] = texts(html, "#filter-error")
      assert error != ""
      assert levels(html) == ["site"]
      refute @hostile_node in values(html, "#topic-tree [data-tree-node]", "data-tree-node")
    end
  end

  describe "criterion 2: a payload with invisible characters" do
    test "shows the escapes and keeps U+FE0F in the text view and the JSON view" do
      topic = "site/payload"
      put_message!(topic, ~s({"k\u2060":"\u061C\u{E0041}\u00AD \u2764\uFE0F"}))
      view = open()

      shown = ~s("⟨U+061C⟩⟨U+E0041⟩⟨U+00AD⟩ \u2764\uFE0F")

      assert texts(select(view, topic), "#detail-payload") == [~s({"k⟨U+2060⟩":) <> shown <> "}"]

      assert texts(set_view(view, "json"), "#detail-payload") ==
               [~s({\n  "k⟨U+2060⟩": ) <> shown <> "\n}"]

      [hex] = texts(set_view(view, "hex"), "#detail-payload")
      assert hex =~ "e2 81 a0"
    end
  end
end
