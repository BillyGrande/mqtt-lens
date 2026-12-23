defmodule MqttLensWeb.TopicsLiveCrTest do
  @moduledoc """
  Topic names with a carriage return (CR) in `MqttLensWeb.TopicsLive` (ml-ljf, criteria 1 to 5).

  An HTML parser changes CR and CRLF in an attribute to LF. So a button that holds the raw
  name `"a\\rb"` sends `"a\\nb"`, and the page shows "Topic not found" or a different topic.

  ## Contract: the attribute form of a path

    * `data-tree-node`, `phx-value-node` and `phx-value-topic` hold the path with each CR as
      `"+"`. All other characters stay as they are. No attribute holds a raw CR.
    * `select_topic` and `expand_node` change each `"+"` back to CR before the access check.
      `MqttLens.Authz.visible?/2` and `MqttLens.Store` get the real name.
    * `set_filter` does not change its value: there `"+"` is the MQTT wildcard.
    * The form is not ambiguous. A topic name has no `"+"` (MQTT-3.3.2-2): the ingest drops
      such a message, and `Authz.visible?/2` is false for such a name.

  ## Method

  The render goes through an HTML parser. A test finds a button by the text that the user
  sees, takes the parsed value of its attribute and sends this value, as a browser does.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Authz
  alias MqttLens.Display
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicComponents
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @path_attributes ["data-tree-node", "phx-value-node", "phx-value-topic"]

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

  # --- helpers: LiveView ------------------------------------------------------------------

  defp new_conn(scope), do: logged_in_conn(create_session!(%{scope: scope}))

  defp open(scope \\ scope(["#"])) do
    {:ok, view, _html} = live(new_conn(scope), "/")
    view
  end

  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp expand(view, node), do: render_click(view, "expand_node", %{"node" => node})

  # Stores one message for each topic and broadcasts them in one batch.
  defp batch(view, messages) do
    items = for {topic, payload} <- messages, do: {topic, put_message!(topic, payload).seq}
    message = {:mqtt_lens, :batch, items}
    :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  # --- helpers: HTML ----------------------------------------------------------------------

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp present?(html, selector), do: not Enum.empty?(query(html, selector))
  defp texts(html, selector), do: html |> query(selector) |> Enum.map(&LazyHTML.text/1)

  defp text(html, selector) do
    found = texts(html, selector)
    assert length(found) == 1, "expected one #{selector} in: #{html}"
    found |> hd() |> String.trim()
  end

  # The parsed values of one attribute, in the order of the render.
  defp values(html, name), do: html |> query("[#{name}]") |> LazyHTML.attribute(name)

  # The parsed value that a click on the button of `event` sends. The button is in the one
  # element `row` whose first `label` has the text `shown`.
  defp value(html, {row, label}, shown, event, name) do
    found =
      for item <- query(html, row),
          [first | _below] = item |> LazyHTML.query(label) |> Enum.map(&LazyHTML.text/1),
          String.trim(first) == shown,
          do: item

    assert length(found) == 1, "expected one #{row} with the text #{shown} in: #{html}"
    [item] = found
    # The own button of a tree node comes before the buttons of the nodes below it.
    [value | _below] =
      item |> LazyHTML.query("[phx-click='#{event}']") |> LazyHTML.attribute(name)

    value
  end

  @tree {"#topic-tree [data-tree-node]", "[data-tree-level]"}
  @list {"#message-list [data-message]", "[data-message-topic]"}

  # Clicks as a browser does it: the event has the value of the parsed attribute.
  defp click_topic(view, place, shown) do
    select(view, value(render(view), place, shown, "select_topic", "phx-value-topic"))
  end

  defp click_expand(view, shown) do
    expand(view, value(render(view), @tree, shown, "expand_node", "phx-value-node"))
  end

  defp levels(html), do: texts(html, "#topic-tree [data-tree-level]")

  defp assert_detail(html, topic, payload) do
    refute present?(html, "#topic-not-found"), "#{inspect(topic)} is not found"
    assert text(html, "#detail-topic") == Display.sanitize(topic)
    assert text(html, "#detail-payload") == payload
  end

  # The page in a form that two renders can be compared: with no wrapper and no CSRF token.
  defp stable(html) do
    page = query(html, ".topics-page")
    assert Enum.count(page) == 1
    Regex.replace(~r/<input[^>]*name="_csrf_token"[^>]*>/, LazyHTML.to_html(page), "")
  end

  # --- helpers: trace ---------------------------------------------------------------------

  # The topics that the LiveView gives to `Authz.visible?/2` and to the Store, for `fun`.
  defp checked_topics(view, fun) do
    pid = view.pid
    session = :trace.session_create(:topics_live_cr_probe, self(), [])

    try do
      for mfa <- [{Authz, :visible?, 2}, {Store, :last, 1}, {Store, :count, 1}] do
        Code.ensure_loaded!(elem(mfa, 0))
        assert :trace.function(session, mfa, true, [:local]) > 0, "no #{inspect(mfa)}"
      end

      :trace.process(session, pid, true, [:call])
      fun.()
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
      drain_trace(pid, [])
    after
      :trace.session_destroy(session)
    end
  end

  defp drain_trace(pid, acc) do
    receive do
      {:trace, ^pid, :call, {module, fun, args}} ->
        drain_trace(pid, [{module, fun, List.last(args)} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # --- criterion 1: the attributes --------------------------------------------------------

  describe "the attributes hold each CR as + (criterion 1):" do
    test "the tree" do
      for topic <- ["a\rb", "n\r1/\r\r/le\r\naf"], do: put_message!(topic, "x")
      view = open()
      # The raw names, so that this test does not depend on the change back to CR.
      expand(view, "n\r1")
      html = expand(view, "n\r1/\r\r")

      assert levels(html) == [
               "a⟨U+000D⟩b",
               "n⟨U+000D⟩1",
               "⟨U+000D⟩⟨U+000D⟩",
               "le⟨U+000D⟩⟨U+000A⟩af"
             ]

      assert values(html, "data-tree-node") == ["a+b", "n+1", "n+1/++", "n+1/++/le+\naf"]
      assert values(html, "phx-value-node") == ["n+1", "n+1/++"]
      assert values(html, "phx-value-topic") == ["a+b", "n+1/++/le+\naf"]
    end

    test "the message list" do
      html = batch(open(), [{"a\rb", "x"}, {"\rn/le\r\naf\r", "x"}])

      assert html
             |> query("#message-list [phx-value-topic]")
             |> LazyHTML.attribute("phx-value-topic") ==
               ["+n/le+\naf+", "a+b"]
    end

    test "no raw CR is in the source, before a parser changes it" do
      for topic <- ["a\rb", "n\r1/le\r\naf"], do: put_message!(topic, "x")

      static = scope(["#"]) |> new_conn() |> get("/") |> html_response(200)
      assert "a⟨U+000D⟩b" in levels(static)
      refute static =~ "\r"

      message = %{
        topic: "a\rb",
        size: 1,
        qos: 0,
        retain: false,
        received_at: ~U[2026-01-01 00:00:00Z]
      }

      list = render_component(&TopicComponents.message_list/1, messages: [{"m-1", message}])
      assert list =~ "a⟨U+000D⟩b"
      refute list =~ "\r"
    end

    test "no other attribute holds the name" do
      put_message!("n\r1/a\rb", "x")
      view = open()
      expand(view, "n\r1")
      select(view, "n\r1/a\rb")
      html = batch(view, [{"n\r1/a\rb", "y"}])
      assert_detail(html, "n\r1/a\rb", "y")

      names =
        for {name, value} <- html |> query("*") |> LazyHTML.attributes() |> List.flatten(),
            value =~ ~r/n[\r\n+]1|a[\r\n+]b/,
            uniq: true,
            do: name

      assert Enum.sort(names) == @path_attributes
    end

    test "a name without CR does not change" do
      topics = ["a\nb", "a\tb", "a b", "a%0Db", "a&amp;b", "a\\rb", "\u202Eé\"<b>"]
      for topic <- topics, do: put_message!("n\n1/" <> topic, "x")
      view = open()
      html = expand(view, "n\n1")
      paths = topics |> Enum.map(&("n\n1/" <> &1)) |> Enum.sort()

      assert values(html, "data-tree-node") == ["n\n1" | paths]
      assert values(html, "phx-value-node") == ["n\n1"]
      assert values(html, "phx-value-topic") == paths

      for path <- paths, do: assert_detail(select(view, path), path, "x")
    end
  end

  # --- criterion 2: the change back to CR ---------------------------------------------------

  describe "+ in an event becomes CR before the access check (criterion 2):" do
    test "select_topic gives the real name to Authz and to the Store" do
      put_message!("a\rb/\r\r", "x")
      view = open()
      calls = checked_topics(view, fn -> select(view, "a+b/++") end)

      assert Enum.uniq(calls) == [
               {Authz, :visible?, "a\rb/\r\r"},
               {Store, :last, "a\rb/\r\r"},
               {Store, :count, "a\rb/\r\r"}
             ]
    end

    test "select_topic of a hidden name gives it to Authz and not to the Store" do
      put_message!("hid\rden/x", "x")
      view = open(scope(["#"], ["hid\rden/#"]))
      calls = checked_topics(view, fn -> select(view, "hid+den/x") end)

      assert Enum.uniq(calls) == [{Authz, :visible?, "hid\rden/x"}]
    end

    test "expand_node opens and closes the node of the real name" do
      put_message!("n\r1/a\rb/leaf", "x")
      view = open()

      assert levels(expand(view, "n+1")) == ["n⟨U+000D⟩1", "a⟨U+000D⟩b"]
      assert levels(expand(view, "n+1/a+b")) == ["n⟨U+000D⟩1", "a⟨U+000D⟩b", "leaf"]
      assert levels(expand(view, "n+1/a+b")) == ["n⟨U+000D⟩1", "a⟨U+000D⟩b"]
      assert levels(expand(view, "n+1")) == ["n⟨U+000D⟩1"]
    end

    test "set_filter keeps + as the wildcard" do
      for topic <- ["a\rb/x", "c/x", "c/y"], do: put_message!(topic, "x")
      view = open()

      html = render_submit(view, "set_filter", %{"filter" => "+/x"})
      refute present?(html, "#filter-error")
      assert levels(html) == ["a⟨U+000D⟩b", "c"]
      assert levels(expand(view, "c")) == ["a⟨U+000D⟩b", "c", "x"]
    end
  end

  # --- criterion 3: a click --------------------------------------------------------------------

  describe "a click with the value that an HTML parser gives (criterion 3):" do
    test "a topic with CR opens from the tree" do
      put_message!("a\rb", "payload-cr")
      assert_detail(click_topic(open(), @tree, "a⟨U+000D⟩b"), "a\rb", "payload-cr")
    end

    test "a topic with CR opens from the message list" do
      view = open()
      batch(view, [{"n\r1/a\rb", "payload-cr"}])

      assert_detail(
        click_topic(view, @list, "n⟨U+000D⟩1/a⟨U+000D⟩b"),
        "n\r1/a\rb",
        "payload-cr"
      )
    end

    test "a level with CR opens and closes, and a topic below it opens" do
      put_message!("n\r1/m\r\r2/leaf\r", "payload-leaf")
      view = open()

      assert levels(click_expand(view, "n⟨U+000D⟩1")) == ["n⟨U+000D⟩1", "m⟨U+000D⟩⟨U+000D⟩2"]
      html = click_expand(view, "m⟨U+000D⟩⟨U+000D⟩2")
      assert levels(html) == ["n⟨U+000D⟩1", "m⟨U+000D⟩⟨U+000D⟩2", "leaf⟨U+000D⟩"]
      assert html |> query("[aria-expanded='true']") |> Enum.count() == 2

      html = click_topic(view, @tree, "leaf⟨U+000D⟩")
      assert_detail(html, "n\r1/m\r\r2/leaf\r", "payload-leaf")

      assert levels(click_expand(view, "n⟨U+000D⟩1")) == ["n⟨U+000D⟩1"]
    end

    test "a new message of the open topic changes the detail" do
      put_message!("a\rb", "payload-1")
      view = open()
      click_topic(view, @tree, "a⟨U+000D⟩b")

      assert_detail(batch(view, [{"a\rb", "payload-2"}]), "a\rb", "payload-2")
    end
  end

  # --- criterion 4: names that differ only in CR and LF ------------------------------------------

  describe "names that differ only in CR and LF are different topics (criterion 4):" do
    # name => the text that the user sees
    @names %{
      "a\nb" => "a⟨U+000A⟩b",
      "a\rb" => "a⟨U+000D⟩b",
      "a\r\nb" => "a⟨U+000D⟩⟨U+000A⟩b",
      "a\n\rb" => "a⟨U+000A⟩⟨U+000D⟩b"
    }

    test "a click in the tree opens the correct topic" do
      for {topic, shown} <- @names, do: put_message!(topic, "payload of #{shown}")
      view = open()

      for {topic, shown} <- @names do
        assert_detail(click_topic(view, @tree, shown), topic, "payload of #{shown}")
      end
    end

    test "a click in the message list opens the correct topic" do
      view = open()
      batch(view, for({topic, shown} <- @names, do: {topic, "payload of #{shown}"}))

      for {topic, shown} <- @names do
        assert_detail(click_topic(view, @list, shown), topic, "payload of #{shown}")
      end
    end

    test "an expand opens the correct level" do
      # The text of a name has "+" ("U+000D"), so it cannot be a level.
      names = Enum.with_index(@names)
      for {{node, _shown}, n} <- names, do: put_message!("#{node}/leaf-#{n}", "x")

      for {{_node, shown}, n} <- names do
        html = click_expand(open(), shown)
        assert Enum.sort(levels(html)) == Enum.sort(["leaf-#{n}" | Map.values(@names)])
      end
    end
  end

  # --- criterion 5: forged values ------------------------------------------------------------------

  describe "a forged value with + gives no data of a hidden topic (criterion 5):" do
    # A deny filter, no allow filter, and a name with "+" (the ingest drops it).
    @hidden ["events/secrets/hid\rden", "inter\rnal/hid\rden", "events/hid+den"]
    @hidden_payload "HIDDEN-PAYLOAD-4711"

    setup do
      put_message!("events/ok\r", "visible-payload")
      for topic <- @hidden, do: put_message!(topic, @hidden_payload)
      %{view: open(scope(["events/#"], ["events/secrets/#"]))}
    end

    test "select_topic renders the same as for a topic that does not exist", %{view: view} do
      missing = view |> select("events/miss+ing") |> stable()
      assert present?(missing, "#topic-not-found")

      for topic <- @hidden do
        # Self-check: + works for a visible topic, and the page changes.
        assert_detail(select(view, "events/ok+"), "events/ok\r", "visible-payload")

        html = select(view, String.replace(topic, "\r", "+"))
        refute html =~ @hidden_payload
        assert stable(html) == missing
      end
    end

    test "expand_node changes nothing, as for a node that does not exist", %{view: view} do
      html = expand(view, "events")
      assert levels(html) == ["events", "ok⟨U+000D⟩"]
      before = stable(html)
      assert stable(expand(view, "miss+ing")) == before

      for node <- ["inter+nal", "events/secrets", "events/secrets/hid+den", "events/hid+den"] do
        assert stable(expand(view, node)) == before
      end
    end
  end
end
