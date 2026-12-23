defmodule MqttLensWeb.TopicsLiveXssTest do
  @moduledoc """
  The XSS corpus (`MqttLensWeb.XssCorpus`) through each view of `MqttLensWeb.TopicsLive`
  (ml-dek.7, criteria 1 and 2).

  Specs: architecture/testing.md ("XSS corpus"), features/web-security.md ("Rendering
  untrusted content"), architecture/threat-model.md (T5, T20). The elements are in the
  contracts of `topics_live_test.exs` and `topics_live_updates_test.exs`.

  ## Method

  Each corpus item goes through all places: the tree levels, the detail topic, the text, JSON
  and hex views and the message list; in the static render, in the connected render, and after
  Dispatcher batches. A harmless twin goes through the same steps. For each step:

    * The parsed page has the same elements and the same attribute names as the page of the
      twin. Thus no part of the item became markup.
    * No element has an `on*` attribute. No attribute has `javascript:`, `<`, `>` or a control
      or bidi character.
    * No text has a raw control, bidi or zero-width character.
    * The text in each place is the expected text of the corpus.

  ## The raw path attributes

  `data-tree-node`, `phx-value-node` and `phx-value-topic` have the raw topic path (contract of
  ml-dek.3): the server must get back the name as it is stored. A browser runs nothing from
  these attributes and does not show them. For these three attributes only, the test permits
  the exact path of the item and no other value. Each other attribute has no exception. A CR in
  the path is `"+"` in these attributes, because an HTML parser changes CR to LF (ml-ljf).

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Authz.Topic
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive
  alias MqttLensWeb.XssCorpus

  @moduletag :capture_log

  @raw_path_attrs ["data-tree-node", "phx-value-node", "phx-value-topic"]
  @views ["text", "json", "hex"]
  @tree_interval_ms 10

  setup do
    put_test_env(LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    put_test_env(TopicsLive, tree_interval_ms: @tree_interval_ms)
    start_test_sessions(max_per_sub: 1_000)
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

  # --- helpers: the steps ------------------------------------------------------------

  defp new_conn, do: logged_in_conn(create_session!(%{scope: scope(["#"])}))

  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_view(view, name), do: render_click(view, "set_view", %{"view" => name})

  # Stores one message and broadcasts its batch. Returns the render after the batch.
  defp batch(view, topic, payload) do
    entry = put_message!(topic, payload)
    message = {:mqtt_lens, :batch, [{topic, entry.seq}]}
    :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not true after 1 s")

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end

  # The page after each step, for one topic and one payload in a new Store: step => html.
  defp pages(topic, payload) do
    start_test_store()

    # A page that is open before the topic exists gets it from a batch.
    # The interval is long, so the timer cannot refresh the tree before the first render. Then
    # the test sends the message of the timer (ml-46y).
    {:ok, early, _html} = live(new_conn(), "/")
    Application.put_env(:mqtt_lens, TopicsLive, tree_interval_ms: 60_000)
    early_list = batch(early, topic, payload)
    Application.put_env(:mqtt_lens, TopicsLive, tree_interval_ms: @tree_interval_ms)
    refute present?(early_list, "[data-tree-node]"), "the tree refresh came before :early_list"
    send(early.pid, :tree_tick)
    _ = :sys.get_state(early.pid)
    early_tree = render(early)
    assert present?(early_tree, "[data-tree-node]"), "no tree refresh before :early_tree"

    conn = get(new_conn(), "/")
    static = html_response(conn, 200)
    {:ok, view, _html} = live(conn)
    connected = render(view)

    for node <- parents(topic), do: render_click(view, "expand_node", %{"node" => node})
    expanded = render(view)

    selected = select(view, topic)
    after_event = for name <- @views, into: %{}, do: {{:event, name}, set_view(view, name)}

    # The new last message gets into the detail and the list with no user event.
    after_batch =
      for name <- @views, into: %{} do
        set_view(view, name)
        {{:batch, name}, batch(view, topic, payload)}
      end

    stop_supervised!(Store)

    %{
      early_list: early_list,
      early_tree: early_tree,
      static: static,
      connected: connected,
      expanded: expanded,
      selected: selected
    }
    |> Map.merge(after_event)
    |> Map.merge(after_batch)
  end

  # The nodes from the root to the topic. The last one is the topic.
  defp path(topic) do
    topic |> String.split("/") |> Enum.scan(fn level, prefix -> prefix <> "/" <> level end)
  end

  defp parents(topic), do: topic |> path() |> Enum.drop(-1)

  # A harmless topic with the same number of levels.
  defp twin_topic(topic) do
    topic
    |> String.split("/")
    |> Enum.with_index(fn _level, n -> "level#{n}" end)
    |> Enum.join("/")
  end

  # --- helpers: HTML -----------------------------------------------------------------

  defp parse(html), do: LazyHTML.from_document(html)
  defp query(html, selector), do: html |> parse() |> LazyHTML.query(selector)
  defp present?(html, selector), do: not Enum.empty?(query(html, selector))
  defp texts(html, selector), do: html |> query(selector) |> Enum.map(&LazyHTML.text/1)

  defp text(html, selector) do
    assert [text] = texts(html, selector), "expected one #{selector}"
    text
  end

  # The path as the raw path attributes hold it: each CR is "+" (ml-ljf).
  defp attribute_path(path), do: String.replace(path, "\r", "+")

  # All elements of the page: {tag, attributes}.
  defp elements(tree) do
    Enum.flat_map(tree, fn
      {tag, attributes, children} when is_binary(tag) -> [{tag, attributes} | elements(children)]
      _text_or_comment -> []
    end)
  end

  defp text_nodes(tree) do
    Enum.flat_map(tree, fn
      {tag, _attributes, children} when is_binary(tag) -> text_nodes(children)
      text when is_binary(text) -> [text]
      _comment -> []
    end)
  end

  # The page with no text and no attribute values.
  defp skeleton(tree) do
    for {tag, attributes, children} when is_binary(tag) <- tree do
      {tag, attributes |> Enum.map(&elem(&1, 0)) |> Enum.sort(), skeleton(children)}
    end
  end

  defp assert_same_markup(pages, twin_pages) do
    assert Map.keys(pages) == Map.keys(twin_pages)

    for {step, html} <- pages do
      markup = html |> parse() |> LazyHTML.to_tree() |> skeleton()
      twin_markup = twin_pages[step] |> parse() |> LazyHTML.to_tree() |> skeleton()
      assert markup == twin_markup, "the item changed the markup in step #{inspect(step)}"
    end
  end

  defp assert_inert(pages, topic) do
    paths = topic |> path() |> Enum.map(&attribute_path/1)

    for {step, html} <- pages do
      tree = html |> parse() |> LazyHTML.to_tree()

      for {tag, attributes} <- elements(tree), {name, value} <- attributes do
        place = "#{name} of <#{tag}> in step #{inspect(step)}: #{inspect(value)}"
        assert_inert_attribute(name, value, paths, place)
      end

      for text <- text_nodes(tree) do
        refute text =~ XssCorpus.forbidden_char(),
               "raw control or bidi character in step #{inspect(step)}: #{inspect(text)}"
      end
    end
  end

  defp assert_inert_attribute(name, value, paths, place) when name in @raw_path_attrs,
    do: assert(value in paths, "not the path of the topic: #{place}")

  defp assert_inert_attribute(name, value, _paths, place) do
    refute name =~ ~r/\Aon/i, "event handler attribute #{place}"
    refute value =~ ~r/javascript:/i, place
    refute value =~ ~r/[<>]/, place
    refute value =~ XssCorpus.forbidden_char(), place
  end

  # node => the text of its level.
  defp levels(html) do
    for row <- query(html, "#topic-tree [data-tree-node]"), into: %{} do
      [node] = LazyHTML.attribute(row, "data-tree-node")
      [level | _below] = row |> LazyHTML.query("[data-tree-level]") |> Enum.map(&LazyHTML.text/1)
      {node, level}
    end
  end

  # --- criterion 1: the corpus ---------------------------------------------------------

  describe "the corpus (criterion 1)" do
    @markup [
      "<script>",
      "<img src=x onerror=",
      "javascript:",
      ~S|"><svg onload=|,
      "\u202E",
      "\u200B",
      "\u001B",
      "\u009B"
    ]

    test "has each kind of hostile text in the topics, the payloads and the JSON payloads" do
      topics = Enum.map(XssCorpus.topics(), & &1.source)
      payloads = Enum.map(XssCorpus.payloads(), & &1.source)

      # {keys, values} of the JSON objects.
      objects =
        for payload <- payloads, {:ok, %{} = object} <- [JSON.decode(payload)], do: object

      keys = Enum.flat_map(objects, &Map.keys/1)
      values = objects |> Enum.flat_map(&Map.values/1) |> List.flatten()

      for part <- @markup, {place, list} <- [t: topics, p: payloads, k: keys, v: values] do
        assert Enum.any?(list, &String.contains?(&1, part)), "#{inspect(part)} not in #{place}"
      end
    end

    test "has invalid UTF-8 and a payload above 64 KiB" do
      payloads = Enum.map(XssCorpus.payloads(), & &1.source)

      assert Enum.any?(payloads, &(not String.valid?(&1)))
      assert Enum.any?(XssCorpus.invalid_topics(), &(not String.valid?(&1)))
      assert Enum.any?(payloads, &(byte_size(&1) > 65_536))
    end

    test "each topic is a valid MQTT topic, and each invalid topic is not" do
      for %{source: source} <- XssCorpus.topics(), do: assert(Topic.validate_topic(source) == :ok)

      for name <- XssCorpus.invalid_topics(),
          do: assert({:error, _reason} = Topic.validate_topic(name))
    end
  end

  # --- criterion 2: topic names ----------------------------------------------------------

  describe "a hostile topic name is only text in each place (criterion 2):" do
    for {%{name: name}, index} <- Enum.with_index(XssCorpus.topics()) do
      @index index
      test "#{name}" do
        %{source: topic, shown: shown} = Enum.at(XssCorpus.topics(), @index)
        pages = pages(topic, "harmless")

        twin_pages = pages(twin_topic(topic), "harmless")
        assert_same_markup(pages, twin_pages)
        assert_inert(pages, topic)

        # The tree: only the first level at first, then all levels.
        shown_levels = String.split(shown, "/")
        nodes = topic |> path() |> Enum.map(&attribute_path/1) |> Enum.zip(shown_levels)
        first = Map.new(Enum.take(nodes, 1))

        for step <- [:early_tree, :static, :connected],
            do: assert(levels(pages[step]) == first, "step #{step}")

        for step <- [:expanded, :selected, {:event, "text"}, {:batch, "hex"}],
            do: assert(levels(pages[step]) == Map.new(nodes), "step #{inspect(step)}")

        # The detail.
        assert String.trim(text(pages.selected, "#topic-detail #detail-topic")) == shown

        for name <- @views, kind <- [:event, :batch] do
          assert String.trim(text(pages[{kind, name}], "#topic-detail #detail-topic")) == shown
        end

        # The message list: one entry for each batch.
        list = "#message-list [data-message-topic]"
        assert texts(pages.early_list, list) == [shown]
        assert texts(pages[{:event, "hex"}], list) == []

        for {name, count} <- [{"text", 1}, {"json", 2}, {"hex", 3}],
            do: assert(texts(pages[{:batch, name}], list) == List.duplicate(shown, count))

        # The source of the static page, before a parser reads it. "<" is in each page.
        for level <- String.split(topic, "/"),
            level =~ ~r/[<>"']/ and not String.contains?(twin_pages.static, level),
            do: refute(pages.static =~ level)
      end
    end

    test "a name that is not a valid topic name is in no place" do
      for topic <- XssCorpus.invalid_topics() do
        start_test_store()
        {:ok, view, _html} = live(new_conn(), "/")
        list = batch(view, topic, "alert(payload)")
        # A valid topic in the next batch: the tree update after it has all topics.
        batch(view, "harmless", "harmless")
        wait_until(fn -> levels(render(view)) == %{"harmless" => "harmless"} end)
        static = new_conn() |> get("/") |> html_response(200)

        for html <- [list, render(view), select(view, topic), static] do
          refute html =~ "alert("
          assert Map.keys(levels(html)) -- ["harmless"] == []
        end

        assert Process.alive?(view.pid)
        stop_supervised!(Store)
      end
    end
  end

  # --- criterion 2: payloads ---------------------------------------------------------------

  describe "a hostile payload is only text in each view (criterion 2):" do
    @topic "corpus/item"

    for {%{name: name}, index} <- Enum.with_index(XssCorpus.payloads()) do
      @index index
      test "#{name}" do
        item = Enum.at(XssCorpus.payloads(), @index)
        pages = pages(@topic, item.source)

        assert_same_markup(pages, pages(@topic, item.twin))
        assert_inert(pages, @topic)

        # A new page starts with the text view.
        assert_payload(pages.selected, "text", item)

        for name <- @views,
            kind <- [:event, :batch],
            do: assert_payload(pages[{kind, name}], name, item)

        # No payload before the user selects the topic, and none in the message list.
        for step <- [:early_list, :early_tree, :static, :connected, :expanded],
            do: refute(present?(pages[step], "#detail-payload"))

        for {_step, html} <- pages do
          for text <- texts(html, "#message-list"),
              do: refute(text =~ ~r/alert|script|<|harmless|U\+/)
        end
      end
    end
  end

  defp assert_payload(html, view, item) do
    refute present?(html, "#detail-payload *"), "an element in the payload, view #{view}"

    case expected(view, item) do
      :error ->
        refute present?(html, "#detail-payload")
        refute text(html, "#detail-view-error") =~ ~r/alert|script|<|U\+/

      {:shown, shown} ->
        # Not `==` in the assert: the diff of two texts of 64 KiB is too slow.
        same? = String.trim(text(html, "#detail-payload")) == String.trim(shown)
        assert same?, "the #{view} view does not show the expected text"
        refute present?(html, "#detail-view-error")
    end

    if item.cut, do: assert(text(html, "#detail-truncated") =~ "#{byte_size(item.source)}")
  end

  defp expected("hex", item), do: {:shown, XssCorpus.hex(item.source)}
  defp expected("text", %{text: :hex} = item), do: {:shown, XssCorpus.hex(item.source)}
  defp expected("text", %{text: {:text, shown}}), do: {:shown, shown}
  defp expected("json", %{json: {:json, shown}}), do: {:shown, shown}
  defp expected("json", %{json: :error}), do: :error
end
