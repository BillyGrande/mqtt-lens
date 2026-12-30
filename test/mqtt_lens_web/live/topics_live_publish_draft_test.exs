defmodule MqttLensWeb.TopicsLivePublishDraftTest do
  @moduledoc """
  The draft and the confirmation of `MqttLensWeb.TopicsLive` (ml-orl.8, criteria 1, 3 and 4).

  Spec: features/publish.md, P4.3, P4.8 to P4.11 and P8.4. The contract of the elements is in
  `MqttLensWeb.PublishPage`.

  Choices that the spec does not name (the strict ones):

    * A new `prepare_publish` removes the old draft at once, also when the new one is refused.
    * A `confirm_publish` with a different ID also removes the draft of the page.
    * A `cancel_publish` or a newer `prepare_publish` makes an older result void, also a refusal.

  Not async: the tests use registered processes and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLens.PublisherSetup,
    only: [publish_calls: 0, publish_calls: 1, topic: 0, wait_until: 1]

  import MqttLensWeb.PublishPage
  import Phoenix.LiveViewTest

  alias MqttLens.PublishSetup
  alias MqttLensWeb.StoreFixtures

  @moduletag :capture_log

  @css Path.expand("../../../assets/css/app.css", __DIR__)

  # Unicode White_Space, with no U+0020. The escape rule for topic names has a part of them.
  @white_space [0x0009, 0x000A, 0x000B, 0x000C, 0x000D, 0x0085, 0x00A0, 0x1680] ++
                 Enum.to_list(0x2000..0x200A) ++ [0x2028, 0x2029, 0x202F, 0x205F, 0x3000]

  # Bidi, zero-width and other invisible characters, a variation selector and controls.
  @invisible [0x0000, 0x001B, 0x007F, 0x00AD, 0x061C, 0x200B, 0x200D, 0x200E, 0x202E] ++
               [0x2060, 0x2066, 0x3164, 0xFE0F, 0xFEFF, 0xE0041]

  # {payload, text on the page}
  @shown [
    {"on", "on"},
    {"", ""},
    {" on", "⟨U+0020⟩on"},
    {"on ", "on⟨U+0020⟩"},
    {"  a  b   c  ", "⟨U+0020⟩⟨U+0020⟩a  b   c⟨U+0020⟩⟨U+0020⟩"},
    {" ", "⟨U+0020⟩"},
    {"   ", "⟨U+0020⟩⟨U+0020⟩⟨U+0020⟩"},
    {"a\nb", "a⟨U+000A⟩b"},
    {"\na\n", "⟨U+000A⟩a⟨U+000A⟩"},
    {"a\r\n\tb", "a⟨U+000D⟩⟨U+000A⟩⟨U+0009⟩b"},
    {"on\u00A0", "on⟨U+00A0⟩"},
    {"\u202Eno\u202C", "⟨U+202E⟩no⟨U+202C⟩"},
    {"o\u200Bn", "o⟨U+200B⟩n"},
    {"❤\uFE0F", "❤⟨U+FE0F⟩"},
    {"a⟨U+000A⟩b", "a⟨U+000A⟩b"},
    {~s({"a": "é", "b": [1,  2]}), ~s({"a": "é", "b": [1,  2]})},
    {"<img src=x onerror=alert(1)>&amp;", "<img src=x onerror=alert(1)>&amp;"}
  ]

  defp mark(code), do: "⟨U+#{code |> Integer.to_string(16) |> String.pad_leading(4, "0")}⟩"

  defp wide_page(world_opts \\ []) do
    world = start_page_world(world_opts)
    {view, token} = open()
    %{world: world, view: view, token: token}
  end

  # A new minute for the limits of the user and of the app.
  defp next(world), do: PublishSetup.advance(world, 60_000)

  describe "P4.8: the user sees exactly what the app will send" do
    test "the marks of the payload, the number of bytes, and the same bytes to the broker" do
      %{world: world, view: view} = wide_page()

      for {payload, shown} <- @shown do
        id = draft!(view, topic(), payload)
        assert text(view, "#publish-draft-payload") == shown, inspect(payload)
        assert text(view, "#publish-draft-topic") == topic()
        assert text(view, "#publish-draft-size") |> squish() == "#{byte_size(payload)} bytes"

        confirm(view, id)
        assert wait_until(fn -> not shows?(view, "#publish-busy") end)
        assert [%{topic: "lab/test/a/set", payload: ^payload}] = publish_calls(20)
        next(world)
      end
    end

    test "each white space character that is not a space, and each invisible one, is a mark" do
      %{world: world, view: view} = wide_page()

      for code <- @white_space ++ @invisible do
        payload = "a" <> <<code::utf8>> <> "b" <> <<code::utf8>>
        draft!(view, topic(), payload)
        shown = text(view, "#publish-draft-payload")
        assert shown == "a#{mark(code)}b#{mark(code)}", "U+#{Integer.to_string(code, 16)}"
        next(world)
      end
    end

    test "the text of a mark has more bytes than the character" do
      %{view: view} = wide_page()
      draft!(view, topic(), "\n")

      character =
        {text(view, "#publish-draft-payload"), squish(text(view, "#publish-draft-size"))}

      draft!(view, topic(), "⟨U+000A⟩")
      written = {text(view, "#publish-draft-payload"), squish(text(view, "#publish-draft-size"))}

      assert character == {"⟨U+000A⟩", "1 bytes"}
      assert written == {"⟨U+000A⟩", "12 bytes"}
    end

    # The display escape set for topic names has no usual white space, so such a topic is valid.
    test "the topic has the same marks" do
      %{view: view} = wide_page()

      for {topic, shown} <- [
            {"lab/test/a  b/set", "lab/test/a  b/set"},
            {"lab/test/a\u00A0b/set", "lab/test/a⟨U+00A0⟩b/set"},
            {"lab/test/\u3000/set", "lab/test/⟨U+3000⟩/set"},
            {"lab/test/<b>/set", "lab/test/<b>/set"}
          ] do
        draft!(view, topic)
        assert text(view, "#publish-draft-topic") == shown
      end
    end

    test "a space at the start or the end of the topic is a mark" do
      start_page_world(publish: [allowed_topics: ["lab/+"]])
      {view, _token} = open(%{publish_scope: PublishSetup.scope(["lab/+"])})
      draft!(view, "lab/a ")
      assert text(view, "#publish-draft-topic") == "lab/a⟨U+0020⟩"
    end

    test "no raw character is in the HTML, and no payload becomes markup" do
      %{view: view} = wide_page()
      draft!(view, topic(), "<b id=evil>\u202E\u200B\u00A0</b><script>alert(1)</script>")
      html = view |> query("#publish-draft") |> LazyHTML.to_html()

      refute html =~ ~r/[\x{202E}\x{200B}\x{00A0}]/u
      refute html =~ "&nbsp;"
      refute shows?(view, "#publish-draft :is(#evil, b, script)")
    end

    test "the page does not join two spaces into one" do
      %{view: view} = wide_page()
      draft!(view, topic(), "a  b")
      css = File.read!(@css)

      for id <- ["publish-draft-topic", "publish-draft-payload"] do
        element = query(view, "##{id}")
        assert [tag] = LazyHTML.tag(element)
        classes = element |> LazyHTML.attribute("class") |> Enum.flat_map(&String.split/1)
        selectors = ["##{id}" | Enum.map(classes, &".#{&1}")]

        assert tag == "pre" or Enum.any?(classes, &keeps_spaces?/1) or
                 Enum.any?(selectors, &css_keeps_spaces?(css, &1)),
               "#{id} has no white-space rule"
      end
    end

    test "the confirmation has QoS 0, not retained, Send and Cancel" do
      %{view: view} = wide_page()
      refute shows?(view, "#publish-draft")
      id = draft!(view)

      shown = squish(text(view, "#publish-draft"))
      assert shown =~ "QoS 0"
      assert shown =~ ~r/not retained/i
      # 128 bits (P4.9).
      assert id =~ ~r/\A[0-9a-f]{32}\z/

      for {event, label} <- [{"confirm_publish", "Send"}, {"cancel_publish", "Cancel"}] do
        button = query(view, ~s{#publish-draft button[type=button][phx-click="#{event}"]})
        assert squish(LazyHTML.text(button)) == label
      end
    end
  end

  test "prepare_publish sends nothing and writes no audit line (P6.1)" do
    %{world: world, view: view} = wide_page()
    draft!(view)
    assert publish_calls() == []
    assert PublishSetup.lines(world) == []
  end

  describe "P4.9: at most one draft" do
    setup do
      wide_page()
    end

    test "a new prepare_publish replaces it", %{view: view} do
      old = draft!(view, topic(), "first")
      new = draft!(view, "lab/test/b/set", "second")

      assert old != new
      assert Enum.count(query(view, "#publish-draft")) == 1
      assert text(view, "#publish-draft-topic") == "lab/test/b/set"
      refute render(view) =~ "first"

      confirm(view, new)
      assert [%{topic: "lab/test/b/set", payload: "second"}] = publish_calls()
    end

    test "a new prepare_publish that is refused leaves no old draft", %{view: view} do
      old = draft!(view, topic(), "first")
      prepare(view, "lab/other", "second")
      await_result(view, ~r/^Not sent\./)

      refute shows?(view, "#publish-draft")
      confirm(view, old)
      assert publish_calls() == []
    end

    test "an ID of a different draft sends nothing, and removes the draft",
         %{view: view, world: world} do
      id = draft!(view)

      for other <- ["", "nil", String.upcase(id) <> "x", String.duplicate("0", 32)] do
        confirm(view, other)
        await_result(view, ~r/^Not sent\../)
        refute shows?(view, "#publish-draft"), inspect(other)
      end

      confirm(view, id)
      assert publish_calls() == []
      lines = PublishSetup.await_lines(world, 5)
      assert Enum.map(lines, & &1["reason"]) == List.duplicate("draft_missing", 5)
      assert Enum.map(lines, & &1["topic"]) == List.duplicate(nil, 5)
    end

    test "it is valid for 60 s", %{view: view, world: world} do
      id = draft!(view)
      age_draft(view, 61_000)
      confirm(view, id)

      await_result(view, ~r/^Not sent\../)
      assert publish_calls() == []
      assert [%{"reason" => "draft_expired"}] = PublishSetup.await_lines(world, 1)
    end

    test "just below 60 s it is valid", %{view: view} do
      id = draft!(view)
      age_draft(view, 50_000)
      confirm(view, id)
      await_result(view, sent_text())
    end

    test "cancel_publish removes it, sends nothing and writes nothing",
         %{view: view, world: world} do
      cancel(view)
      id = draft!(view)
      cancel(view)

      refute shows?(view, "#publish-draft")
      assert shows?(view, "#publish-form")
      assert result(view) == ""
      assert PublishSetup.lines(world) == []

      confirm(view, id)
      assert publish_calls() == []
      assert [%{"reason" => "draft_missing"}] = PublishSetup.await_lines(world, 1)
    end

    test "the buttons of the page work", %{view: view} do
      draft!(view)
      view |> element(~s{#publish-draft button[phx-click="cancel_publish"]}) |> render_click()
      refute shows?(view, "#publish-draft")

      draft!(view)
      view |> element(~s{#publish-draft button[phx-click="confirm_publish"]}) |> render_click()
      await_result(view, sent_text())
      assert [%{payload: "on"}] = publish_calls()
    end
  end

  describe "P4.11, criterion 4: a reconnect or a reload" do
    test "gives a page with no draft, and the old confirmation sends nothing" do
      %{view: view, token: token, world: world} = wide_page()
      id = draft!(view)

      # The draft of a page is only for this page, also while the page is open.
      second = open_page(token)
      refute shows?(second, "#publish-draft")
      confirm(second, id)
      await_result(second, ~r/^Not sent\../)
      assert shows?(view, "#publish-draft")

      Process.flag(:trap_exit, true)
      ref = Process.monitor(view.pid)
      Process.exit(view.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000

      third = open_page(token)
      refute shows?(third, "#publish-draft")
      assert result(third) == ""
      confirm(third, id)
      await_result(third, ~r/^Not sent\../)

      assert publish_calls() == []
      lines = PublishSetup.await_lines(world, 2)
      assert Enum.map(lines, & &1["reason"]) == ["draft_missing", "draft_missing"]
    end
  end

  describe "only the result of the newest prepare_publish counts" do
    setup do
      context = wide_page()
      hold_calls(context.view)
      context
    end

    test "an older draft that comes later is void", %{view: view} do
      prepare(view, topic(), "old")
      old = await_held()
      prepare(view, topic(), "new")
      release(await_held())
      assert text(view, "#publish-draft-payload") == "new"

      release(old)
      assert text(view, "#publish-draft-payload") == "new"
      assert result(view) == ""
    end

    test "an older draft that comes first is void too", %{view: view} do
      prepare(view, topic(), "old")
      old = await_held()
      prepare(view, topic(), "new")
      new = await_held()

      release(old)
      refute shows?(view, "#publish-draft")
      release(new)
      assert text(view, "#publish-draft-payload") == "new"
    end

    test "an older refusal is void", %{view: view, world: world} do
      prepare(view, "lab/other", "old")
      old = await_held()
      prepare(view, topic(), "new")
      release(await_held())
      release(old)

      assert text(view, "#publish-draft-payload") == "new"
      assert result(view) == ""
      # The call still ran to its end, so the refusal has its audit line (P6.1).
      assert [%{"reason" => "not_permitted"}] = PublishSetup.lines(world)
    end

    test "a draft that comes after cancel_publish is void", %{view: view} do
      prepare(view)
      call = await_held()
      cancel(view)
      release(call)

      refute shows?(view, "#publish-draft")
      assert result(view) == ""
      assert publish_calls() == []
    end
  end

  describe "P8.4: a topic that the user cannot read" do
    test "the confirmation says so, and no message of the topic shows" do
      start_page_world()
      {view, _token} = open(%{scope: StoreFixtures.scope(["other/#"])})
      id = draft!(view)
      assert squish(text(view, "#publish-draft-unreadable")) != ""

      confirm(view, id)
      await_result(view, sent_text())
      %{seq: seq} = StoreFixtures.put_message!(topic(), "BACK-1")
      message = {:mqtt_lens, :batch, [{topic(), seq}]}
      :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
      render_click(view, "select_topic", %{"topic" => topic()})

      refute shows?(view, "[data-message]")
      refute render(view) =~ "BACK-1"
      assert shows?(view, "#topic-not-found")
    end

    test "a deny filter of the scope counts, and a topic that the user can read has no text" do
      start_page_world()
      {view, _token} = open(%{scope: StoreFixtures.scope(["lab/#"], ["lab/test/b/#"])})

      draft!(view, "lab/test/b/set")
      assert shows?(view, "#publish-draft-unreadable")
      draft!(view, "lab/test/a/set")
      refute shows?(view, "#publish-draft-unreadable")
    end
  end

  defp keeps_spaces?(class), do: class in ["whitespace-pre-wrap", "whitespace-break-spaces"]

  # The rules of app.css have one line each.
  defp css_keeps_spaces?(css, selector) do
    css
    |> String.split("\n")
    |> Enum.any?(fn line ->
      [head | body] = String.split(line, "{", parts: 2)

      head =~ ~r/#{Regex.escape(selector)}(?![\w-])/ and
        Enum.join(body) =~
          ~r/whitespace-(pre-wrap|break-spaces)|white-space: *(pre-wrap|break-spaces)/
    end)
  end
end
