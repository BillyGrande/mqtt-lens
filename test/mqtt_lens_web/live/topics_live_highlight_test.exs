defmodule MqttLensWeb.TopicsLiveHighlightTest do
  @moduledoc """
  Tests of the option that highlights the topics that get messages in the tree of
  `MqttLensWeb.TopicsLive` (ml-v7e.1, the server side of criteria 1 to 10). The animation, the
  keyboard and the focus need a browser: `e2e/tests/topics_highlight.spec.ts` checks them.

  ## Contract (the criteria do not name all of these, the tests fix them)

    * The page has one button for the option:

        | State | `phx-click` | Text |
        |---|---|---|
        | off (a new page) | `highlight_on` | `Highlight updates` |
        | on | `highlight_off` | `Stop highlight` |

      The text gives the state, so the button has no `aria-pressed`.

    * The event to the browser is `push_event(socket, "highlight", %{nodes: nodes})`, with no
      other key. `nodes` is a list with no duplicate, in no fixed order. Each value has the
      form of `TopicTree.to_attribute/1`, the same as `data-tree-node`.
    * The row of a topic is the deepest row on the page that is the topic or one of its parents:
      the first prefix of the topic that is not an open node, or the topic itself.
    * The event comes only from the `:tree_tick` of the page, in the same message as the change
      of the tree. After it, the waiting rows are gone: the next tick sends nothing.
    * With at most 500 waiting rows, the event has them all. The limit counts the rows, not the
      messages, and a hidden topic uses no place.
    * `pause`, `set_filter`, `highlight_off` and the open or close of a node empty the waiting
      rows. No other event and no resync does this. The option itself stays as it is after
      `pause`, `resume`, `set_filter` and `expand_node`.

  ## Method

  The interval of the tree is longer than each test, and the test sends `:tree_tick` itself. So
  a test knows which messages came before a tick. Two tests use the real timer.

  The test client gives each event to the test process before it answers `render/1`. So after a
  render, an event that is not in the mailbox did not occur.

  Not async: the tests replace the registered process `MqttLens.Store` and change the
  application env.
  """
  use MqttLensWeb.ConnCase, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog
  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Authz
  alias MqttLens.Authz.ScopeGenerators
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive
  alias MqttLensWeb.TopicTree
  alias MqttLensWeb.TopicTreeCache
  alias MqttLensWeb.XssCorpus

  @moduletag :capture_log

  @on "[phx-click='highlight_on']"
  @off "[phx-click='highlight_off']"
  @max_nodes 500

  # The timer goes to the next multiple of the interval. This one is 11 days, so no multiple
  # comes in a test.
  @no_tick 1_000_000_000

  @hidden "events/secrets/hidden-k9"

  setup do
    put_test_env(LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    set_interval(@no_tick)
    start_test_sessions(max_per_sub: 1_000)
    start_test_store()

    # `authz_denied` is an info line.
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  # --- helpers -----------------------------------------------------------------------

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

  defp set_interval(ms), do: put_test_env(TopicsLive, tree_interval_ms: ms)

  defp default_scope, do: scope(["telemetry/#", "events/#"], ["events/secrets/#"])
  defp token(scope), do: create_session!(%{scope: scope})

  defp open(scope \\ default_scope()), do: open_token(token(scope))

  defp open_token(token) do
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    view
  end

  # A page with the option on and with the nodes `expanded` open.
  defp open_on(expanded \\ [], scope \\ default_scope()) do
    view = open(scope)
    for node <- expanded, do: expand(view, node)
    assert_on(click(view, "highlight_on"))
    view
  end

  # A click on the one button of the event.
  defp click(view, event), do: view |> element("[phx-click='#{event}']") |> render_click()

  # The event with no button: a page can also send an event that it does not offer.
  defp send_event(view, event), do: render_click(view, event, %{})
  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_filter(view, filter), do: render_submit(view, "set_filter", %{"filter" => filter})

  # Opens or closes a node.
  defp toggle(view, node),
    do: render_click(view, "expand_node", %{"node" => TopicTree.to_attribute(node)})

  defp expand(view, node) do
    html = toggle(view, node)
    assert expanded?(html, node), "the node #{inspect(node)} did not open"
    html
  end

  defp put_item!(topic), do: {topic, put_message!(topic, "x").seq}
  defp put_topics!(topics), do: Enum.map(topics, &put_item!/1)

  # Stores one message for each topic and broadcasts them in one batch.
  defp messages(view, topics), do: batch(view, put_topics!(topics))

  # Broadcasts one message of the Dispatcher. Returns the render after the page handled it.
  defp batch(view, items), do: server_message(view, {:mqtt_lens, :batch, items})
  defp resync(view), do: server_message(view, {:mqtt_lens, :resync})

  defp server_message(view, message) do
    broadcast(message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp broadcast(message),
    do: :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)

  # Many waiting batches, so that the page finds an overload of its mailbox.
  defp overload(view, items) do
    :ok = :sys.suspend(view.pid)
    for item <- items, do: broadcast({:mqtt_lens, :batch, [item]})
    :ok = :sys.resume(view.pid)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  # The nodes of each "highlight" event that is in the mailbox now, in the order of the events.
  defp highlights(view) do
    render(view)
    drain_highlights(view.proxy, [])
  end

  defp drain_highlights({ref, _topic, _pid} = proxy, acc) do
    receive do
      {^ref, {:push_event, "highlight", payload}} ->
        assert %{nodes: nodes} = payload
        assert Map.keys(payload) == [:nodes]
        assert is_list(nodes) and nodes != []
        assert Enum.uniq(nodes) == nodes, "a duplicate node: #{inspect(nodes)}"
        assert length(nodes) <= @max_nodes
        drain_highlights(proxy, [Enum.sort(nodes) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # One tree tick. No event was there before it. Returns the events of the tick.
  defp tick(view) do
    assert highlights(view) == [], "an event before the tree tick"
    send(view.pid, :tree_tick)
    _ = :sys.get_state(view.pid)
    highlights(view)
  end

  # The option works on this page: a new message gives its row.
  defp assert_works(view, topic \\ "telemetry/works", node \\ "telemetry") do
    messages(view, [topic])
    assert tick(view) == [[node]]
  end

  # --- helpers: HTML -----------------------------------------------------------------

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp count(html, selector), do: html |> query(selector) |> Enum.count()
  defp text(html, selector), do: html |> query(selector) |> LazyHTML.text() |> squish()
  defp attribute(html, selector, name), do: html |> query(selector) |> LazyHTML.attribute(name)
  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  # The values of `data-tree-node` of all rows on the page.
  defp rows(html), do: attribute(html, "#topic-tree [data-tree-node]", "data-tree-node")

  defp expanded?(html, node) do
    value = TopicTree.to_attribute(node)

    Enum.any?(query(html, "#topic-tree [phx-click='expand_node']"), fn button ->
      LazyHTML.attribute(button, "phx-value-node") == [value] and
        LazyHTML.attribute(button, "aria-expanded") == ["true"]
    end)
  end

  # The deepest row of the page for a topic, found only with the HTML of the page.
  defp deepest_row(rows, topic) do
    path = TopicTree.to_attribute(topic)

    rows
    |> Enum.filter(&(&1 == path or String.starts_with?(path, &1 <> "/")))
    |> Enum.max_by(&byte_size/1)
  end

  defp message_topics(html) do
    for topic <- query(html, "#message-list > [data-message] [data-message-topic]"),
        do: topic |> LazyHTML.text() |> String.trim()
  end

  defp assert_off(html), do: assert_button(html, @on, @off, "Highlight updates")
  defp assert_on(html), do: assert_button(html, @off, @on, "Stop highlight")

  defp assert_button(html, button, other, text) do
    assert count(html, button) == 1
    assert count(html, other) == 0
    assert count(html, "button#{button}[type='button']") == 1
    assert text(html, button) == text
    assert attribute(html, button, "aria-pressed") == []
    html
  end

  # The page in a form that two renders can be compared: with no wrapper (only `render/1` of
  # the test client adds it) and no CSRF token (it is masked again in each render).
  defp stable(html) do
    page = query(html, ".topics-page")
    assert Enum.count(page) == 1
    Regex.replace(~r/<input[^>]*name="_csrf_token"[^>]*>/, LazyHTML.to_html(page), "")
  end

  # --- helpers: trace ----------------------------------------------------------------

  # What the LiveView process does while `fun` runs: the names of the functions of `Store` that
  # it calls, the number of the trees that it asks for, and the messages that it sends to the
  # browser, as text.
  defp record(view, fun) do
    pid = view.pid
    browser = :sys.get_state(pid).socket.transport_pid
    session = :trace.session_create(:topics_live_highlight_probe, self(), [])

    try do
      {:module, Store} = Code.ensure_loaded(Store)
      {:module, TopicTreeCache} = Code.ensure_loaded(TopicTreeCache)
      assert :trace.function(session, {Store, :_, :_}, true, [:local]) > 0
      assert :trace.function(session, {TopicTreeCache, :fetch, 3}, true, [:local]) == 1
      :trace.process(session, pid, true, [:call, :send])
      fun.()
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
      events = drain_trace(pid, [])

      %{
        # The notices of the page read `stats` at their own times.
        store: for({:call, {Store, name, _args}} <- events, name != :stats, do: name),
        trees: Enum.count(events, &match?({:call, {TopicTreeCache, :fetch, _args}}, &1)),
        sent: for({:send, message, ^browser} <- events, do: full_text(message))
      }
    after
      :trace.session_destroy(session)
    end
  end

  defp drain_trace(pid, acc) do
    receive do
      {:trace, ^pid, :call, mfa} -> drain_trace(pid, [{:call, mfa} | acc])
      {:trace, ^pid, :send, message, to} -> drain_trace(pid, [{:send, message, to} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp full_text(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  # --- criterion 1 -----------------------------------------------------------------------

  describe "a new page (criterion 1)" do
    test "has one button Highlight updates, in the static page and in the open page" do
      html = logged_in_conn(token(default_scope())) |> get("/") |> html_response(200)
      assert_off(html)
      assert_off(render(open()))
    end

    test "sends no event, whatever messages come" do
      view = open()
      messages(view, ["telemetry/a", "events/a", @hidden])
      assert tick(view) == []
      messages(view, ["telemetry/a"])
      resync(view)
      assert tick(view) == []
      overload(view, put_topics!(for n <- 1..100, do: "telemetry/n#{n}"))
      assert tick(view) == []
      assert_off(render(view))

      # Self-check: the same page sends the event after a click.
      click(view, "highlight_on")
      assert_works(view)
    end

    test "is off, also when an other page of the same session has the option on" do
      token = token(default_scope())
      first = open_token(token)
      click(first, "highlight_on")
      second = open_token(token)
      assert_off(render(second))

      messages(first, ["telemetry/a"])
      assert tick(second) == []
      assert tick(first) == [["telemetry"]]
      assert_off(render(second))
    end
  end

  # --- criterion 2 -----------------------------------------------------------------------

  describe "highlight_on (criterion 2)" do
    test "changes the button, and a message gives one event at the next tick" do
      view = open()
      assert_on(click(view, "highlight_on"))

      messages(view, ["telemetry/a"])
      # `tick/1` also checks that no event comes before the tick.
      assert tick(view) == [["telemetry"]]
      assert_on(render(view))
    end

    test "each tick has only the rows of the messages after the last tick" do
      put_topics!(["telemetry/a", "events/a"])
      view = open_on()
      messages(view, ["telemetry/a"])
      assert tick(view) == [["telemetry"]]
      assert tick(view) == []
      messages(view, ["events/a"])
      assert tick(view) == [["events"]]
      messages(view, ["telemetry/a", "events/a"])
      assert tick(view) == [["events", "telemetry"]]
      assert tick(view) == []
    end

    test "messages from before the click give nothing" do
      view = open()
      messages(view, ["telemetry/a"])
      click(view, "highlight_on")
      assert tick(view) == []
      assert_works(view)
    end

    test "the event of a new topic comes in the same message as its new row" do
      put_topics!(["telemetry/a"])
      view = open_on(["telemetry"])
      messages(view, ["telemetry/fresh-k3"])
      refute "telemetry/fresh-k3" in rows(render(view))

      traced = record(view, fn -> assert tick(view) == [["telemetry/fresh-k3"]] end)
      assert "telemetry/fresh-k3" in rows(render(view))

      assert [message] = Enum.filter(traced.sent, &(&1 =~ ~s("highlight")))
      # One time in the event, and more times in the row.
      assert length(String.split(message, "telemetry/fresh-k3")) - 1 > 1
    end

    test "the timer of the page sends the event with no other help" do
      set_interval(50)
      view = open_on()
      messages(view, ["telemetry/a"])
      assert_push_event(view, "highlight", %{nodes: ["telemetry"]}, 5_000)
    end
  end

  # --- criterion 3 -----------------------------------------------------------------------

  describe "the row of a topic (criterion 3)" do
    # {name, topics in the Store, open nodes in the order of the clicks, topics of the
    #  messages, nodes of the event as data-tree-node}
    @cases [
      {"a closed branch, for a topic some levels below it", ["t/dev/a/x"], [], ["t/dev/a/x"],
       ["t"]},
      {"a closed branch, one time for many topics below it", ["t/a", "t/b", "t/c/d"], [],
       ["t/a", "t/b", "t/c/d", "t/a"], ["t"]},
      {"a topic below an open branch, and not its parent", ["t/a", "t/b"], ["t"], ["t/a"],
       ["t/a"]},
      {"the closed branch below open branches", ["t/dev/a/x/y", "t/dev/b"], ["t", "t/dev"],
       ["t/dev/a/x/y"], ["t/dev/a"]},
      {"a topic below three open branches", ["t/dev/a/x"], ["t", "t/dev", "t/dev/a"],
       ["t/dev/a/x"], ["t/dev/a/x"]},
      {"an open branch and a closed branch", ["t/a", "t/b", "u/a", "u/b"], ["t"], ["t/a", "u/b"],
       ["t/a", "u"]},
      {"an open node that is a topic, for its own message", ["t/a", "t/a/b"], ["t", "t/a"],
       ["t/a"], ["t/a"]},
      {"an open node that is a topic, for a topic below it", ["t/a", "t/a/b"], ["t", "t/a"],
       ["t/a/b"], ["t/a/b"]},
      {"an open node that is a topic, for the two", ["t/a", "t/a/b"], ["t", "t/a"],
       ["t/a", "t/a/b"], ["t/a", "t/a/b"]},
      {"a closed node that is a topic, for the two", ["t", "t/a"], [], ["t", "t/a"], ["t"]},
      {"a topic of the first level", ["t"], [], ["t"], ["t"]},
      {"whole levels only", ["dev/a", "device/b/c", "de"], ["dev"], ["device/b/c", "de", "dev/a"],
       ["de", "dev/a", "device"]},
      {"an empty level, closed", ["a//b", "a/c"], ["a"], ["a//b"], ["a/"]},
      {"an empty level, open", ["a//b", "a/c"], ["a", "a/"], ["a//b"], ["a//b"]},
      {"an empty level below a closed node", ["a//b"], [], ["a//b"], ["a"]},
      {"an empty first level, closed", ["/a", "/b"], [], ["/a"], [""]},
      {"an empty first level, open", ["/a", "/b/c"], [""], ["/a", "/b/c"], ["/a", "/b"]},
      {"an empty last level", ["a/", "a/b"], ["a"], ["a/", "a/b"], ["a/", "a/b"]},
      {"only empty levels", ["//"], ["", "/"], ["//"], ["//"]},
      {"a CR in a name, closed", ["a\rb/c", "a\nb/c"], [], ["a\rb/c"], ["a+b"]},
      {"a CR in a name, open", ["a\rb/c\r\nd", "a\nb/c"], ["a\rb"], ["a\rb/c\r\nd", "a\nb/c"],
       ["a+b/c+\nd", "a\nb"]}
    ]

    for {name, stored, expanded, topics, nodes} <- @cases do
      @stored stored
      @expanded_nodes expanded
      @topics topics
      @nodes nodes
      test "#{name}" do
        put_topics!(@stored)
        view = open_on(@expanded_nodes, scope(["#"]))
        messages(view, @topics)
        assert tick(view) == [Enum.sort(@nodes)]
        assert @nodes -- rows(render(view)) == [], "each node is a row on the page"
      end
    end

    test "hostile topic names give the data-tree-node of their rows" do
      topics = for %{source: source} <- XssCorpus.topics(), do: "telemetry/" <> source
      put_topics!(topics)
      view = open_on(["telemetry"])
      messages(view, topics)

      rows = rows(render(view))
      wanted = topics |> Enum.map(&deepest_row(rows, &1)) |> Enum.uniq() |> Enum.sort()
      # Self-check: the rows are below the open node.
      assert length(wanted) > 10
      refute "telemetry" in wanted
      assert tick(view) == [wanted]
    end

    test "names that are not valid topic names give nothing" do
      view = open_on([], scope(["#"]))
      batch(view, for(topic <- XssCorpus.invalid_topics(), do: {topic, 1}))
      assert tick(view) == []
    end

    # One page and one Store for all runs. The open nodes change after each run.
    property "it is the deepest row on the page for random topics and open nodes" do
      scope = scope(["#"], ["a/b/#", "+/secret"])
      view = open_on([], scope)

      check all(
              topics <- list_of(ScopeGenerators.topic(), min_length: 1, max_length: 8),
              choice <- positive_integer(),
              max_runs: 60
            ) do
        messages(view, topics)
        events = tick(view)
        html = render(view)
        rows = rows(html)

        wanted =
          for(topic <- topics, Authz.visible?(scope, topic), do: deepest_row(rows, topic))
          |> Enum.uniq()
          |> Enum.sort()

        assert events == if(wanted == [], do: [], else: [wanted])

        case attribute(html, "#topic-tree [phx-click='expand_node']", "phx-value-node") do
          [] -> :ok
          nodes -> toggle(view, nodes |> Enum.at(rem(choice, length(nodes))) |> from_attribute())
        end
      end
    end

    defp from_attribute(value), do: TopicTree.from_attribute(value)
  end

  # --- criterion 4 -----------------------------------------------------------------------

  describe "SECURITY: hidden topics (criterion 4)" do
    test "a batch with only hidden topics gives no event, also for their closed branch" do
      put_topics!(["events/a", "telemetry/a", @hidden])
      view = open_on([], scope(["#"], ["events/secrets/#", "internal/#"]))
      # Self-check: the branch is on the page and is closed.
      assert "events" in rows(render(view))

      messages(view, [@hidden, "internal/a", "$SYS/brokers/uptime"])
      assert tick(view) == []
      assert_works(view, "events/a", "events")
    end

    test "a hidden topic below an open branch gives no event" do
      put_topics!(["events/a", @hidden])
      view = open_on(["events"])
      messages(view, [@hidden])
      assert tick(view) == []
      messages(view, ["events/a", @hidden])
      assert tick(view) == [["events/a"]]
      refute render(view) =~ "secrets"
    end

    test "a hidden topic next to a visible one adds no node" do
      put_topics!(["telemetry/a", "events/a"])
      view = open_on()
      messages(view, [@hidden, "telemetry/a", @hidden])
      assert tick(view) == [["telemetry"]]
    end

    test "a hidden topic that is an open node gives no event for its own message" do
      put_topics!(["events/dev", "events/dev/a"])
      view = open_on(["events", "events/dev"], scope(["events/#"], ["events/dev"]))
      messages(view, ["events/dev"])
      assert tick(view) == []
      messages(view, ["events/dev", "events/dev/a"])
      assert tick(view) == [["events/dev/a"]]
    end

    test "a topic that the view filter hides gives nothing" do
      put_topics!(["telemetry/a/temp", "telemetry/a/hum", "events/a"])
      view = open_on()
      set_filter(view, "telemetry/+/temp")
      messages(view, ["telemetry/a/hum", "events/a"])
      assert tick(view) == []
      messages(view, ["telemetry/a/hum", "events/a", "telemetry/a/temp"])
      assert tick(view) == [["telemetry"]]
    end

    test "after set_filter no node of the earlier view comes, and the option stays on" do
      put_topics!(["telemetry/a", "events/a"])
      view = open_on()
      messages(view, ["telemetry/a", "events/a"])
      assert_on(set_filter(view, "events/#"))
      assert tick(view) == []

      messages(view, ["telemetry/a"])
      messages(view, ["events/a"])
      assert tick(view) == [["events"]]

      # The first filter comes back, but not the rows from before it.
      messages(view, ["events/a"])
      assert_on(set_filter(view, ""))
      assert tick(view) == []
      messages(view, ["telemetry/a"])
      assert tick(view) == [["telemetry"]]
    end

    test "a filter does not show a topic that the role hides" do
      view = open_on()
      set_filter(view, "events/secrets/#")
      messages(view, [@hidden])
      assert tick(view) == []
      set_filter(view, "#")
      messages(view, [@hidden])
      assert tick(view) == []
      assert_works(view)
    end

    test "nothing about a hidden topic goes to the browser or stays in the page" do
      put_topics!(["events/a", @hidden])
      view = open_on(["events"])

      traced =
        record(view, fn ->
          for _ <- 1..3, do: messages(view, [@hidden])
          refute full_text(:sys.get_state(view.pid)) =~ "hidden-k9"
          assert tick(view) == []
        end)

      refute Enum.any?(traced.sent, &(&1 =~ "hidden-k9" or &1 =~ ~s("highlight")))
      assert traced.store == []

      # Self-check: the trace sees the event of a visible topic.
      traced =
        record(view, fn ->
          messages(view, ["events/a"])
          assert tick(view) == [["events/a"]]
        end)

      assert Enum.any?(traced.sent, &(&1 =~ ~s("highlight")))
    end

    test "each page gets only the rows of its own scope" do
      telemetry = open_on([], scope(["telemetry/#"]))
      events = open_on([], scope(["events/#"]))
      none = open_on([], scope(["other/#"]))
      messages(telemetry, ["telemetry/a", "events/a"])
      assert tick(telemetry) == [["telemetry"]]
      assert tick(events) == [["events"]]
      assert tick(none) == []
    end
  end

  # --- criterion 5 -----------------------------------------------------------------------

  describe "the limits of the event (criterion 5)" do
    test "many batches in one interval give one event with no duplicate" do
      put_topics!(["telemetry/a", "telemetry/b", "events/a"])
      view = open_on(["telemetry"])

      for _ <- 1..30,
          do: messages(view, ["telemetry/a", "telemetry/b", "events/a", "telemetry/a"])

      assert tick(view) == [["events", "telemetry/a", "telemetry/b"]]
      assert tick(view) == []
    end

    test "with the real timer there is at most one event for each interval" do
      put_topics!(["telemetry/a", "events/a"])
      view = open()
      set_interval(100)
      start = System.monotonic_time(:millisecond)
      click(view, "highlight_on")

      for _ <- 1..150 do
        messages(view, ["telemetry/a", "events/a"])
        Process.sleep(5)
      end

      events = highlights(view)
      elapsed = System.monotonic_time(:millisecond) - start
      # Self-check: the ticks come during the messages.
      assert length(events) >= 2
      # A tick can also come at the start and at the end of the time.
      assert length(events) <= div(elapsed, 100) + 2
    end

    test "500 rows are all in one event" do
      topics = for n <- 1..@max_nodes, do: "telemetry/n#{n}"
      put_topics!(topics)
      view = open_on(["telemetry"])
      # The limit counts rows, not messages.
      for _ <- 1..5, do: messages(view, Enum.take(topics, 200))
      messages(view, topics)
      assert tick(view) == [Enum.sort(topics)]
    end

    test "more than 500 rows give one event with at most 500 real nodes" do
      topics = for n <- 1..900, do: "telemetry/n#{n}"
      items = put_topics!(topics)
      view = open_on(["telemetry"])
      for chunk <- Enum.chunk_every(items, 100), do: batch(view, chunk)

      # `tick/1` checks the size and the duplicates.
      assert [nodes] = tick(view)
      assert nodes -- topics == []
      # The rest does not come later.
      assert tick(view) == []
      messages(view, ["telemetry/n900"])
      assert tick(view) == [["telemetry/n900"]]
    end

    test "hidden topics use no place in the limit" do
      put_topics!(["telemetry/a", "events/a"])
      view = open_on(["events"])
      hidden = for n <- 1..1_000, do: {"events/secrets/s#{n}", n}
      for chunk <- Enum.chunk_every(hidden, 500), do: batch(view, chunk)
      messages(view, ["telemetry/a"])
      assert tick(view) == [["telemetry"]]
    end

    test "the waiting rows have a fixed maximum size with many batches and 50 open nodes" do
      parents = for n <- 1..50, do: "r#{n}"
      put_topics!(for parent <- parents, leaf <- ["a", "b"], do: "#{parent}/#{leaf}")
      view = open_on(parents, scope(["#"]))
      # With no list, only the waiting rows can grow.
      click(view, "collapse_list")

      many_rows = fn range ->
        # These messages are not in the Store, so the tree does not grow.
        items = for n <- range, parent <- parents, do: {"#{parent}/x#{n}", n}
        for chunk <- Enum.chunk_every(items, 500), do: batch(view, chunk)
        :erts_debug.flat_size(:sys.get_state(view.pid))
      end

      before = many_rows.(1..100)
      # 10 000 other rows. A kept row is at least two words.
      assert many_rows.(101..300) - before < 1_000

      assert [nodes] = tick(view)
      assert Enum.all?(nodes, &(&1 =~ ~r{\Ar\d+/x\d+\z}))
      assert_works(view, "r1/a", "r1/a")
    end
  end

  # --- criterion 6 -----------------------------------------------------------------------

  describe "highlight_off and pause (criterion 6)" do
    test "after highlight_off no event comes, also not for earlier messages" do
      view = open_on()
      messages(view, ["telemetry/a"])
      assert_off(click(view, "highlight_off"))
      assert tick(view) == []
      messages(view, ["telemetry/a"])
      assert tick(view) == []
    end

    test "messages from before highlight_off do not come after the next highlight_on" do
      view = open_on()
      messages(view, ["telemetry/a"])
      click(view, "highlight_off")
      messages(view, ["events/a"])
      assert_on(click(view, "highlight_on"))
      assert tick(view) == []
      assert_works(view)
    end

    test "after pause no event comes, also not for messages from before it" do
      view = open_on()
      messages(view, ["telemetry/a"])
      assert_on(click(view, "pause"))
      assert tick(view) == []
      messages(view, ["telemetry/a"])
      assert tick(view) == []
    end

    test "resume does not light up the messages from before it, and the option is still on" do
      view = open_on()
      messages(view, ["telemetry/a"])
      click(view, "pause")
      messages(view, ["events/a"])
      assert_on(click(view, "resume"))
      assert tick(view) == []
      assert_works(view)
    end

    test "a paused page can change the option" do
      view = open()
      click(view, "pause")
      html = assert_on(click(view, "highlight_on"))
      assert count(html, "[phx-click='resume']") == 1
      messages(view, ["telemetry/a"])
      assert tick(view) == []
      assert_on(click(view, "resume"))
      assert tick(view) == []
      assert_works(view)

      click(view, "pause")
      html = assert_off(click(view, "highlight_off"))
      assert count(html, "[phx-click='resume']") == 1
      assert_off(click(view, "resume"))
      messages(view, ["telemetry/a"])
      assert tick(view) == []
    end

    # The row of an earlier message is wrong after the change of the open nodes.
    test "the open and the close of a node remove the waiting rows" do
      put_topics!(["telemetry/a", "events/a"])
      view = open_on()
      messages(view, ["telemetry/a", "events/a"])
      assert_on(expand(view, "telemetry"))
      assert tick(view) == []
      messages(view, ["telemetry/a", "events/a"])
      assert tick(view) == [["events", "telemetry/a"]]

      messages(view, ["telemetry/a"])
      html = assert_on(toggle(view, "telemetry"))
      refute expanded?(html, "telemetry")
      assert tick(view) == []
      messages(view, ["telemetry/a"])
      assert tick(view) == [["telemetry"]]
    end
  end

  # --- criterion 7 -----------------------------------------------------------------------

  describe "a resync and an overload (criterion 7)" do
    test "a resync gives no event for the messages that it stands for" do
      view = open_on()
      put_topics!(["telemetry/a", "events/a"])
      resync(view)
      assert tick(view) == []
      # Self-check: the tick got the new tree.
      assert rows(render(view)) == ["events", "telemetry"]
      assert_on(render(view))
      assert_works(view)
    end

    test "a resync does not remove the rows of the messages that came in a batch" do
      view = open_on()
      messages(view, ["telemetry/a"])
      put_topics!(["events/a"])
      resync(view)
      assert tick(view) == [["telemetry"]]
    end

    test "an overload gives no event for the dropped messages and stops nothing" do
      view = open_on()
      overload(view, put_topics!(for n <- 1..100, do: "telemetry/n#{n}"))
      assert tick(view) == []
      # Self-check: the tick got the new tree.
      assert rows(render(view)) == ["telemetry"]
      assert_on(render(view))
      assert_works(view)
    end

    test "the option causes no Store read and no other tree" do
      put_topics!(["telemetry/a", "events/a"])
      view = open()
      select(view, "telemetry/a")

      work = fn ->
        record(view, fn ->
          messages(view, ["telemetry/a", "events/a"])
          send(view.pid, :tree_tick)
          _ = :sys.get_state(view.pid)
        end)
      end

      off = work.()
      # Self-check: the trace sees the reads for the list and the detail, and the tree.
      assert :history in off.store
      assert :last in off.store
      assert off.trees == 1

      change = record(view, fn -> click(view, "highlight_on") end)
      assert {change.store, change.trees} == {[], 0}

      on = work.()
      assert highlights(view) == [["events", "telemetry"]]
      assert {on.store, on.trees} == {off.store, off.trees}

      change = record(view, fn -> click(view, "highlight_off") end)
      assert {change.store, change.trees} == {[], 0}
    end
  end

  # --- criterion 8 -----------------------------------------------------------------------

  describe "the list and the hold (criterion 8)" do
    test "a minimized list and a held list change nothing for the option" do
      view = open_on()
      assert_on(click(view, "collapse_list"))
      assert_works(view)
      assert_on(click(view, "expand_list"))
      assert_works(view)
      assert_on(render_hook(view, "hold", %{}))
      assert_works(view)
      assert_on(render_hook(view, "release", %{}))
      assert_works(view)
    end

    test "the option changes nothing for the list, the hold and the minimized list" do
      view = open()
      messages(view, ["telemetry/a"])
      click(view, "highlight_on")
      messages(view, ["telemetry/b"])
      tick(view)
      assert message_topics(render(view)) == ["telemetry/b", "telemetry/a"]

      render_hook(view, "hold", %{})
      html = click(view, "highlight_off")
      assert count(html, "[data-list-hold]") == 1
      html = messages(view, ["telemetry/c"])
      assert message_topics(html) == ["telemetry/b", "telemetry/a"]

      click(view, "collapse_list")
      html = click(view, "highlight_on")
      assert count(html, "#message-list") == 0
      assert count(html, "[phx-click='expand_list']") == 1
    end

    test "the events of the other parts of the page keep the waiting rows" do
      put_topics!(["telemetry/a"])
      view = open_on()
      messages(view, ["telemetry/a"])
      select(view, "telemetry/a")
      render_click(view, "set_view", %{"view" => "hex"})
      render_hook(view, "hold", %{})
      render_hook(view, "release", %{})
      click(view, "collapse_list")
      click(view, "expand_list")
      assert tick(view) == [["telemetry"]]
    end
  end

  # --- criterion 9 -----------------------------------------------------------------------

  describe "a repeated event (criterion 9)" do
    test "a second highlight_on changes nothing and keeps the waiting rows" do
      view = open_on()
      messages(view, ["telemetry/a"])
      before = stable(render(view))
      assert stable(send_event(view, "highlight_on")) == before
      assert tick(view) == [["telemetry"]]
      assert_on(render(view))
    end

    test "highlight_off on a page with the option off changes nothing" do
      view = open()
      messages(view, ["telemetry/a"])
      before = stable(render(view))
      assert stable(send_event(view, "highlight_off")) == before
      assert tick(view) == []

      click(view, "highlight_on")
      click(view, "highlight_off")
      assert_off(send_event(view, "highlight_off"))
      messages(view, ["telemetry/a"])
      assert tick(view) == []
      click(view, "highlight_on")
      assert_works(view)
    end
  end

  # --- criterion 10 ----------------------------------------------------------------------

  describe "a forged event (criterion 10)" do
    test "highlight_on with a parameter changes nothing and is logged with no value" do
      view = open()
      assert_forged(view, "highlight_on")
      assert_off(render(view))
      messages(view, ["telemetry/a"])
      assert tick(view) == []
    end

    test "highlight_off with a parameter changes nothing and is logged with no value" do
      view = open_on()
      messages(view, ["telemetry/a"])
      assert_forged(view, "highlight_off")
      assert_on(render(view))
      assert tick(view) == [["telemetry"]]
    end

    test "the name of the event to the browser is not an event of the page" do
      view = open_on()

      log =
        capture_log(fn ->
          render_hook(view, "highlight", %{"nodes" => ["FORGED-MARKER"]})
        end)

      assert log =~ "authz_denied"
      assert log =~ "event=unknown"
      refute log =~ "FORGED-MARKER"
      assert tick(view) == []
    end

    defp assert_forged(view, event) do
      before = stable(render(view))

      log =
        capture_log(fn ->
          forged = render_hook(view, event, %{"node" => "FORGED-MARKER"})
          assert stable(forged) == before
        end)

      assert log =~ "authz_denied"
      assert log =~ "event=#{event}"
      refute log =~ "FORGED-MARKER"
    end
  end
end
