defmodule MqttLensWeb.TopicsLiveMinimizeTest do
  @moduledoc """
  Tests of the button that minimizes the message list in `MqttLensWeb.TopicsLive`
  (ml-40j.22, the server side of criteria 1 to 10). The length of the page, the keyboard and
  the focus need a browser: `e2e/tests/topics_minimize.spec.ts` checks them.

  The contracts of `topics_live_updates_test.exs` and `topics_live_scroll_test.exs` stay
  valid for a page with an open list.

  ## Contract (the criteria do not name all of these, the tests fix them)

    * The section of the list is the `<section>` around `#message-list-title`. It has one
      button for this function:

        | State | `phx-click` | Text |
        |---|---|---|
        | open | `collapse_list` | `Minimize` |
        | minimized | `expand_list` | `Show` |

      The text gives the state, so the button has no `aria-expanded` and no `aria-controls`
      in each state.

    * While minimized, the section has only the title and the button: no `#message-list`, no
      `[data-message]` and no row of the hold (`role="status"`, `[data-list-hold]`,
      `[phx-click="release"]`).
    * While minimized, no batch and no resync reads `Store.history/1`, and no message to the
      browser has a list entry. The page keeps nothing for the list.
    * `expand_list` starts an empty list, as `resume` does. It does not read the Store for
      the messages that the list missed.
    * Pause and minimize are two independent states. A minimized page has the `pause` or the
      `resume` button as each other page.

  Not async: the tests replace the registered process `MqttLens.Store` and change the
  application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Config.Limits
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @section "section:has(#message-list-title)"
  @minimize "[phx-click='collapse_list']"
  @show "[phx-click='expand_list']"

  @hidden "events/secrets/hidden-k9"

  setup do
    put_test_env(LiveLimits, events_per_second: 100_000)
    put_test_env(TopicsLive, tree_interval_ms: 10)
    start_test_sessions()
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

  defp token,
    do: create_session!(%{scope: scope(["telemetry/#", "events/#"], ["events/secrets/#"])})

  defp open do
    {:ok, view, _html} = live(logged_in_conn(token()), "/")
    view
  end

  # A page with the messages n1 (oldest) to n3 in its open list.
  defp open_with_messages do
    view = open()
    assert message_topics(batch(view, put_items!(1..3))) == topics(3..1//-1)
    view
  end

  # The same page after a click on "Minimize".
  defp open_minimized do
    view = open_with_messages()
    assert_minimized(minimize(view))
    view
  end

  defp minimize(view), do: view |> element(@minimize) |> render_click()
  defp show(view), do: view |> element(@show) |> render_click()
  defp click(view, event), do: view |> element("[phx-click='#{event}']") |> render_click()
  defp hold(view), do: render_hook(view, "hold", %{})
  defp release(view), do: render_hook(view, "release", %{})
  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_filter(view, filter), do: render_submit(view, "set_filter", %{"filter" => filter})

  defp put_item!(topic, payload), do: {topic, put_message!(topic, payload).seq}
  defp put_items!(range), do: for(topic <- topics(range), do: put_item!(topic, "x"))
  defp topics(range), do: for(n <- range, do: "telemetry/n#{n}")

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

  # Waits until the page has no tree update left (ml-t1f).
  defp settle_tree(view),
    do: wait_until(fn -> :sys.get_state(view.pid).socket.assigns.tree_timer == nil end)

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not true in time")

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end

  # --- helpers: HTML -----------------------------------------------------------------

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp count(html, selector), do: html |> query(selector) |> Enum.count()
  defp text(html, selector), do: html |> query(selector) |> LazyHTML.text() |> squish()
  defp attribute(html, selector, name), do: html |> query(selector) |> LazyHTML.attribute(name)
  defp squish(text), do: text |> String.split() |> Enum.join(" ")
  defp payload_text(html), do: text(html, "#detail-payload")

  defp message_topics(html) do
    assert count(html, "#message-list") == 1

    for topic <- query(html, "#message-list > [data-message] [data-message-topic]"),
        do: topic |> LazyHTML.text() |> String.trim()
  end

  defp root_count(html, node),
    do: text(html, "#topic-tree [data-tree-node='#{node}'] [data-tree-count]")

  defp assert_open(html) do
    assert count(html, "#message-list") == 1
    assert count(html, @show) == 0
    assert count(html, "#{@section} #{@minimize}") == 1
    assert text(html, @minimize) == "Minimize"
    assert_no_state_attributes(html, @minimize)
    assert text(html, "#message-list-title") == "New messages"
  end

  defp assert_minimized(html) do
    assert count(html, "#message-list") == 0
    assert count(html, "[data-message]") == 0
    assert count(html, "#{@section} [role='status']") == 0
    assert_not_held(html)

    assert count(html, @minimize) == 0
    assert count(html, "#{@section} #{@show}") == 1
    assert_no_state_attributes(html, @show)
    assert text(html, "#message-list-title") == "New messages"
    assert text(html, @show) == "Show"
    assert count(html, "#{@section} button") == 1
  end

  # The text of the button gives the state (criterion 2).
  defp assert_no_state_attributes(html, button) do
    assert attribute(html, button, "aria-expanded") == []
    assert attribute(html, button, "aria-controls") == []
  end

  defp assert_held(html) do
    assert count(html, "[phx-click='release']") == 1
    assert count(html, "[data-list-hold]") == 1
  end

  defp assert_not_held(html) do
    assert count(html, "[phx-click='release']") == 0
    assert count(html, "[data-list-hold]") == 0
  end

  defp assert_paused(html) do
    assert count(html, "[phx-click='resume']") == 1
    assert count(html, "[phx-click='pause']") == 0
  end

  defp assert_not_paused(html) do
    assert count(html, "[phx-click='resume']") == 0
    assert count(html, "[phx-click='pause']") == 1
  end

  # The page in a form that two renders can be compared: with no wrapper (only `render/1` of
  # the test client adds it) and no CSRF token (it is masked again in each render).
  defp stable(html) do
    page = query(html, ".topics-page")
    assert Enum.count(page) == 1
    Regex.replace(~r/<input[^>]*name="_csrf_token"[^>]*>/, LazyHTML.to_html(page), "")
  end

  # --- helpers: trace ----------------------------------------------------------------

  # What the LiveView process does while `fun` runs: the calls of the functions of `Store`,
  # and the messages that it sends to the browser, as text.
  defp record(view, fun) do
    pid = view.pid
    browser = :sys.get_state(pid).socket.transport_pid
    session = :trace.session_create(:topics_live_minimize_probe, self(), [])

    try do
      {:module, Store} = Code.ensure_loaded(Store)
      assert :trace.function(session, {Store, :_, :_}, true, [:local]) > 0
      :trace.process(session, pid, true, [:call, :send])
      fun.()
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
      events = drain_trace(pid, [])

      %{
        history: for({:call, {Store, :history, args}} <- events, do: args),
        sent:
          for(
            {:send, message, ^browser} <- events,
            do: inspect(message, limit: :infinity, printable_limit: :infinity)
          )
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

  defp sent?(%{sent: sent}, text), do: Enum.any?(sent, &(&1 =~ text))

  # --- criterion 1 -----------------------------------------------------------------------

  describe "a new page (criterion 1)" do
    test "shows the open list and one button Minimize, in the static page and in the open page" do
      html = logged_in_conn(token()) |> get("/") |> html_response(200)
      assert_open(html)
      assert_open(render(open()))
    end

    test "each new page starts with an open list" do
      open_minimized()
      assert_open(render(open()))
    end
  end

  # --- criterion 2 -----------------------------------------------------------------------

  describe "collapse_list (criterion 2)" do
    test "removes the list, its entries and the row of the hold, and shows the button Show" do
      view = open_with_messages()
      # Self-check: the section of an open list has the row of the hold.
      assert count(render(view), "#{@section} [role='status']") == 1

      html = minimize(view)
      assert_minimized(html)
      for topic <- topics(1..3), do: refute(html =~ topic)
    end

    test "works on an empty list" do
      view = open()
      assert_minimized(minimize(view))
      html = show(view)
      assert_open(html)
      assert message_topics(html) == []
    end

    test "is only for the page of the click" do
      view = open_with_messages()
      other = open_with_messages()
      minimize(view)
      assert_open(batch(other, put_items!(4..4)))
      assert "telemetry/n4" in message_topics(render(other))
      assert_minimized(render(view))
    end
  end

  # --- criterion 3 -----------------------------------------------------------------------

  describe "a minimized list stops its updates (criterion 3)" do
    test "a batch adds no entry, sends no entry and reads no history" do
      view = open_with_messages()

      # Self-check: the trace sees the work for an open list.
      open = record(view, fn -> batch(view, put_items!(4..4)) end)
      assert open.history == [["telemetry/n4"]]
      assert sent?(open, "telemetry/n4")

      minimize(view)
      traced = record(view, fn -> for n <- 5..9, do: batch(view, put_items!(n..n)) end)
      assert traced.history == []
      refute sent?(traced, ~r{telemetry/n\d})
      assert_minimized(render(view))
    end

    test "a batch with the selected topic reads no history" do
      view = open_with_messages()
      minimize(view)
      select(view, "telemetry/n1")

      traced = record(view, fn -> batch(view, [put_item!("telemetry/n1", "new-payload")]) end)
      assert traced.history == []
      # Self-check: the detail of this batch goes to the browser.
      assert sent?(traced, "new-payload")
      assert_minimized(render(view))
    end

    test "a resync adds nothing and reads no history" do
      view = open_minimized()

      traced =
        record(view, fn ->
          put_items!(4..6)
          resync(view)
        end)

      assert traced.history == []
      refute sent?(traced, ~r{telemetry/n\d})
      assert_minimized(render(view))
      assert message_topics(show(view)) == []
    end

    test "the resync of a mailbox overload adds nothing and reads no history" do
      view = open_minimized()
      items = put_items!(4..103)
      traced = record(view, fn -> assert_minimized(overload(view, items)) end)
      assert traced.history == []
      refute sent?(traced, ~r{telemetry/n\d})
      assert message_topics(show(view)) == []
    end

    test "the page keeps nothing for the messages that the list missed" do
      view = open_minimized()
      # The same topics again, so that the tree does not change.
      items = fn -> for _ <- 1..20, item <- put_items!(1..5), do: item end
      batch(view, items.())
      settle_tree(view)
      before = state_words(view)

      for _ <- 1..20, do: batch(view, items.())
      settle_tree(view)

      assert_minimized(render(view))
      # 2 000 messages. A kept `seq` with its list cell is at least two words.
      assert state_words(view) - before < 1_000
    end

    defp state_words(view), do: :erts_debug.flat_size(:sys.get_state(view.pid))
  end

  # --- criterion 4 -----------------------------------------------------------------------

  describe "the other parts of a minimized page stay live (criterion 4)" do
    test "the payload and the count of the selected topic, with a batch and with a resync" do
      view = open_with_messages()
      select(view, "telemetry/n1")
      html = minimize(view)
      assert text(html, "#detail-topic") == "telemetry/n1"
      assert payload_text(html) == "x"

      html = batch(view, [put_item!("telemetry/n1", "from-batch")])
      assert payload_text(html) == "from-batch"
      assert text(html, "#detail-count") =~ ~r/(?<!\d)2(?!\d)/

      put_item!("telemetry/n1", "from-resync")
      html = resync(view)
      assert payload_text(html) == "from-resync"
      assert text(html, "#detail-count") =~ ~r/(?<!\d)3(?!\d)/

      last = put_item!("telemetry/n1", "from-overload")
      html = overload(view, put_items!(4..103) ++ [last])
      assert payload_text(html) == "from-overload"
      assert_minimized(html)
    end

    test "a topic that the user selects while the list is minimized" do
      view = open_minimized()
      html = select(view, "telemetry/n2")
      assert text(html, "#detail-topic") == "telemetry/n2"
      assert payload_text(batch(view, [put_item!("telemetry/n2", "new")])) == "new"
      assert_minimized(render(view))
    end

    test "the tree, with a batch and with a resync" do
      view = open_minimized()
      batch(view, put_items!(4..5))
      wait_until(fn -> root_count(render(view), "telemetry") == "5" end)

      put_item!("events/a", "x")
      resync(view)
      wait_until(fn -> root_count(render(view), "events") == "1" end)
      assert_minimized(render(view))
    end

    test "the notices" do
      put_test_env(:limits, %{Limits.load!(%{}) | max_topics: 5})
      view = open_minimized()
      assert count(render(view), "[data-notice='topic-limit']") == 0

      put_items!(4..5)
      # The page reads the state again in at most 5 s (topics_live_notice_test.exs).
      wait_until(fn -> count(render(view), "[data-notice='topic-limit']") == 1 end, 1_000)
      assert_minimized(render(view))
    end
  end

  # --- criterion 5 -----------------------------------------------------------------------

  describe "expand_list (criterion 5)" do
    test "shows an empty list that gets only the messages that come after it" do
      view = open_minimized()
      batch(view, put_items!(4..6))

      traced =
        record(view, fn ->
          html = show(view)
          assert_open(html)
          assert_not_held(html)
          assert message_topics(html) == []
        end)

      assert traced.history == []
      assert message_topics(batch(view, put_items!(7..8))) == topics(8..7//-1)
      assert message_topics(batch(view, put_items!(9..9))) == topics(9..7//-1)
    end

    test "after it, a resync makes the list empty as before" do
      view = open_minimized()
      show(view)
      batch(view, put_items!(4..5))
      html = resync(view)
      assert_open(html)
      assert message_topics(html) == []
      assert message_topics(batch(view, put_items!(6..6))) == ["telemetry/n6"]
    end

    test "after it, the list has at most 200 entries" do
      view = open_minimized()
      show(view)
      for chunk <- Enum.chunk_every(4..253, 50), do: batch(view, put_items!(chunk))
      assert message_topics(render(view)) == topics(253..54//-1)
    end

    test "the list can be minimized and shown again many times" do
      view = open()

      for n <- 1..5 do
        assert message_topics(batch(view, put_items!(n..n))) == ["telemetry/n#{n}"]
        assert_minimized(minimize(view))
        assert_minimized(batch(view, put_items!((n + 100)..(n + 100))))
        assert message_topics(show(view)) == []
      end
    end
  end

  # --- criterion 6 -----------------------------------------------------------------------

  describe "minimize and hold (criterion 6)" do
    test "collapse_list ends a hold, and the list is live after expand_list" do
      view = open_with_messages()
      assert_held(hold(view))
      batch(view, put_items!(4..4))
      assert_minimized(minimize(view))

      html = show(view)
      assert_open(html)
      assert_not_held(html)
      assert message_topics(html) == []

      html = batch(view, put_items!(5..5))
      assert_not_held(html)
      assert message_topics(html) == ["telemetry/n5"]
    end

    test "hold and release change nothing while the list is minimized" do
      view = open_minimized()
      settle_tree(view)
      before = stable(render(view))

      log =
        capture_log(fn ->
          assert stable(hold(view)) == before
          assert stable(release(view)) == before
          assert stable(hold(view)) == before
        end)

      refute log =~ "authz_denied"
      assert_minimized(batch(view, put_items!(4..4)))

      # The last event was a hold. It does not come back with the list.
      html = show(view)
      assert_not_held(html)
      assert message_topics(html) == []
      html = batch(view, put_items!(5..5))
      assert_not_held(html)
      assert message_topics(html) == ["telemetry/n5"]
    end

    test "the list can be held again after expand_list" do
      view = open_minimized()
      show(view)
      batch(view, put_items!(4..5))
      assert_held(hold(view))

      html = batch(view, put_items!(6..6))
      assert message_topics(html) == topics(5..4//-1)
      assert_held(html)

      assert_not_held(release(view))
      assert message_topics(batch(view, put_items!(7..7))) == ["telemetry/n7"]
    end
  end

  # --- criterion 7 -----------------------------------------------------------------------

  describe "minimize and Pause (criterion 7)" do
    # Each sequence ends with a paused page that has an open list.
    for {name, events} <- [
          {"pause, collapse_list, expand_list", ~w(pause collapse_list expand_list)},
          {"collapse_list, pause, expand_list", ~w(collapse_list pause expand_list)}
        ] do
      @events events
      test "#{name}: the page is paused, and its list gets nothing until resume" do
        view = open_with_messages()
        select(view, "telemetry/n1")
        for event <- @events, do: click(view, event)

        html = render(view)
        assert_paused(html)
        assert_open(html)
        assert_not_held(html)
        assert message_topics(html) == []

        items = [put_item!("telemetry/n1", "while-paused") | put_items!(4..5)]
        html = batch(view, items)
        assert message_topics(html) == []
        assert payload_text(html) == "x"
        assert message_topics(resync(view)) == []
        assert_paused(render(view))

        html = click(view, "resume")
        assert_not_paused(html)
        assert_open(html)
        assert message_topics(html) == []
        assert payload_text(html) == "while-paused"
        assert message_topics(batch(view, put_items!(6..6))) == ["telemetry/n6"]
      end
    end

    # Each sequence ends with a page that is not paused and has a minimized list.
    for {name, events} <- [
          {"pause, collapse_list, resume", ~w(pause collapse_list resume)},
          {"collapse_list, pause, resume", ~w(collapse_list pause resume)}
        ] do
      @events events
      test "#{name}: the list stays minimized, and the detail is live" do
        view = open_with_messages()
        select(view, "telemetry/n1")
        for event <- @events, do: click(view, event)

        html = render(view)
        assert_not_paused(html)
        assert_minimized(html)

        items = [put_item!("telemetry/n1", "after-resume") | put_items!(4..4)]
        traced = record(view, fn -> batch(view, items) end)
        assert traced.history == []
        assert payload_text(render(view)) == "after-resume"
        assert_minimized(render(view))

        assert message_topics(show(view)) == []
        assert message_topics(batch(view, put_items!(5..5))) == ["telemetry/n5"]
      end
    end

    test "a paused page that is minimized stays paused" do
      view = open_with_messages()
      select(view, "telemetry/n1")
      click(view, "pause")
      html = minimize(view)
      assert_paused(html)
      assert_minimized(html)

      html = batch(view, [put_item!("telemetry/n1", "while-paused")])
      assert payload_text(html) == "x"
      assert_paused(html)
      assert_minimized(html)

      # The resync of `resume` is for the detail also with no list.
      html = click(view, "resume")
      assert payload_text(html) == "while-paused"
      assert_minimized(html)
    end
  end

  # --- criterion 8 -----------------------------------------------------------------------

  describe "minimize and the view filter (criterion 8)" do
    test "set_filter keeps the list minimized, and then the list has only visible topics" do
      view = open()
      batch(view, [put_item!("telemetry/a", "x"), put_item!("events/a", "x")])
      minimize(view)
      assert_minimized(set_filter(view, "events/#"))
      assert_minimized(batch(view, [put_item!("telemetry/b", "x"), put_item!("events/b", "x")]))

      html = show(view)
      assert_open(html)
      assert message_topics(html) == []

      items = [
        put_item!("telemetry/c", "x"),
        put_item!("events/c", "x"),
        put_item!(@hidden, "HIDDEN-PAYLOAD-4711")
      ]

      html = batch(view, items)
      assert message_topics(html) == ["events/c"]
      refute html =~ "hidden-k9"
    end

    test "a filter that is not valid and no filter also keep the list minimized" do
      view = open_minimized()
      html = set_filter(view, "a/#/b")
      assert count(html, "#filter-error") == 1
      assert_minimized(html)
      assert_minimized(set_filter(view, "events/#"))
      assert_minimized(set_filter(view, ""))

      show(view)
      assert message_topics(batch(view, put_items!(4..4))) == ["telemetry/n4"]
    end

    test "a batch with only hidden topics reads nothing and changes nothing" do
      view = open_minimized()
      settle_tree(view)
      before = stable(render(view))
      hidden = put_item!(@hidden, "HIDDEN-PAYLOAD-4711")

      traced = record(view, fn -> for _ <- 1..5, do: batch(view, [hidden]) end)
      assert traced.history == []
      refute sent?(traced, "hidden-k9")
      assert stable(render(view)) == before
    end
  end

  # --- criterion 9 -----------------------------------------------------------------------

  describe "a repeated event (criterion 9)" do
    test "a second collapse_list changes nothing" do
      view = open_minimized()
      settle_tree(view)
      before = stable(render(view))
      assert stable(render_click(view, "collapse_list", %{})) == before
      assert_open(show(view))
    end

    test "expand_list on an open list keeps its entries" do
      view = open_with_messages()
      settle_tree(view)
      before = stable(render(view))
      assert stable(render_click(view, "expand_list", %{})) == before
      assert message_topics(render(view)) == topics(3..1//-1)

      minimize(view)
      show(view)
      batch(view, put_items!(4..5))
      html = render_click(view, "expand_list", %{})
      assert_open(html)
      assert message_topics(html) == topics(5..4//-1)
      assert message_topics(batch(view, put_items!(6..6))) == topics(6..4//-1)
    end

    test "expand_list on a held list keeps the hold and its entries" do
      view = open_with_messages()
      hold(view)
      batch(view, put_items!(4..4))
      html = render_click(view, "expand_list", %{})
      assert_held(html)
      assert message_topics(html) == topics(3..1//-1)

      # The list missed a message, so it starts again.
      assert message_topics(click(view, "release")) == []
    end

    test "expand_list on an open list of a paused page keeps its entries and the pause" do
      view = open_with_messages()
      click(view, "pause")
      html = render_click(view, "expand_list", %{})
      assert_paused(html)
      assert message_topics(html) == topics(3..1//-1)
    end
  end

  # --- criterion 10 ----------------------------------------------------------------------

  describe "a forged event (criterion 10)" do
    test "collapse_list with a parameter changes nothing and is logged with no value" do
      view = open_with_messages()
      assert_forged(view, "collapse_list")
      assert_open(render(view))
    end

    test "expand_list with a parameter changes nothing and is logged with no value" do
      view = open_minimized()
      assert_forged(view, "expand_list")
      assert_minimized(render(view))
    end

    defp assert_forged(view, event) do
      settle_tree(view)
      before = stable(render(view))

      log =
        capture_log(fn ->
          forged = render_hook(view, event, %{"topic" => "FORGED-MARKER"})
          assert stable(forged) == before
        end)

      assert log =~ "authz_denied"
      assert log =~ "event=#{event}"
      refute log =~ "FORGED-MARKER"
    end
  end
end
