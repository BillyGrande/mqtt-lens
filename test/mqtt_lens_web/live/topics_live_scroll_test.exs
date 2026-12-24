defmodule MqttLensWeb.TopicsLiveScrollTest do
  @moduledoc """
  Tests of the hold of the message list in `MqttLensWeb.TopicsLive` (ml-40j.14, the server
  side of criteria 2, 3, 5 and 6). The scroll positions, the heights and the keyboard need a
  browser: `e2e/tests/topics_scroll.spec.ts` checks them.

  The contracts of `topics_live_updates_test.exs` and `topics_live_resource_test.exs` stay
  valid. They have the selectors of the list and the rules of a page with no hold.

  ## Contract (the criteria do not name these, the tests fix them)

    * The browser sends the event `hold` when the user scrolls down in the message list, and
      `release` shows the new messages again. `MqttLensWeb.LiveEvents` permits both, with no
      parameter, as it permits `pause` and `resume`. The browser sends `hold` with `%{}`.
    * While the list is held, no batch and no resync changes it. This is also true for the
      resync that a mailbox overload causes. The tree, the detail and the notices stay live.
      All events work, and a second `hold` changes nothing.
    * While the list is held, the page has one `[phx-click="release"]` button and one element
      `[data-list-hold]` with a text that says that the list waits. Without a hold it has
      neither. Proposal for the text: "The message list waits while you read."
    * `release` makes the list correct: it shows no message from before a resync that came in
      the hold, no hidden topic, and it has no gap. So the list is a run of the newest
      messages with none missing between two of them. An empty list is also correct (`resume`
      gives one). The next batch goes to the top.
    * A hold gives no way around the access rules: a batch with only hidden topics reads
      nothing and changes nothing, and a new view filter still removes the hidden entries.
    * Hold and Pause: Pause is the stronger one. While the page is paused, it shows only
      `resume`, not the button and the text of the hold, and `release` does not start the
      updates. `resume` ends the pause and the hold.
    * The hold keeps no messages: the state of the process does not grow with them.
    * The scroll area is `#message-list` or an element around it. It has `tabindex="0"` and a
      label (`aria-label`, or `aria-labelledby` with the id of an element that has a text).

  ## Not fixed by these tests

  If a scroll back to the top ends the hold, if a new view filter ends it, a number of the
  new messages in the text, and CSS classes.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLens.Config.Limits
  alias MqttLens.Store
  alias MqttLensWeb.LiveEvents
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @hidden "events/secrets/hidden-k9"
  @hidden_payload "HIDDEN-PAYLOAD-4711"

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

  defp open do
    token = create_session!(%{scope: scope(["telemetry/#", "events/#"], ["events/secrets/#"])})
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    view
  end

  # A page with the messages n1 (oldest) to n3 in its list, that is held.
  defp open_held do
    view = open()
    assert message_topics(batch(view, put_items!(1..3))) == topics(3..1//-1)
    assert message_topics(hold(view)) == topics(3..1//-1)
    view
  end

  defp hold(view), do: render_hook(view, "hold", %{})
  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_filter(view, filter), do: render_submit(view, "set_filter", %{"filter" => filter})

  # Clicks the one button of the event, as the user does.
  defp click(view, event), do: view |> element("[phx-click='#{event}']") |> render_click()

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

  # Waits until the page has no tree update left. A batch starts a tree timer, and its update
  # can come between two renders that a test compares (ml-t1f).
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
  defp text(html, selector), do: html |> query(selector) |> LazyHTML.text() |> String.trim()
  defp payload_text(html), do: text(html, "#detail-payload")

  defp message_topics(html) do
    assert count(html, "#message-list") == 1

    for topic <- query(html, "#message-list > [data-message] [data-message-topic]"),
        do: topic |> LazyHTML.text() |> String.trim()
  end

  defp root_count(html, node),
    do: text(html, "#topic-tree [data-tree-node='#{node}'] [data-tree-count]")

  defp assert_held(html) do
    assert count(html, "[phx-click='release']") == 1
    assert count(html, "[data-list-hold]") == 1
  end

  defp assert_not_held(html) do
    assert count(html, "[phx-click='release']") == 0
    assert count(html, "[data-list-hold]") == 0
  end

  # The page in a form that two renders can be compared: with no wrapper (only `render/1` of
  # the test client adds it) and no CSRF token (it is masked again in each render).
  defp stable(html) do
    page = query(html, ".topics-page")
    assert Enum.count(page) == 1
    Regex.replace(~r/<input[^>]*name="_csrf_token"[^>]*>/, LazyHTML.to_html(page), "")
  end

  # --- helpers: trace ----------------------------------------------------------------

  # The calls of the functions of `module` in the LiveView process while `fun` runs.
  defp calls(view, module, fun) do
    session = :trace.session_create(:topics_live_scroll_probe, self(), [])

    try do
      {:module, ^module} = Code.ensure_loaded(module)
      assert :trace.function(session, {module, :_, :_}, true, [:local]) > 0
      :trace.process(session, view.pid, true, [:call])
      fun.()
      pid = view.pid
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
      drain_trace(pid, [])
    after
      :trace.session_destroy(session)
    end
  end

  defp drain_trace(pid, acc) do
    receive do
      {:trace, ^pid, :call, mfa} -> drain_trace(pid, [mfa | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # --- criterion 3: the hold -------------------------------------------------------------

  describe "a held list (criterion 3)" do
    test "does not change with a batch, and the page says that it waits" do
      view = open()
      batch(view, put_items!(1..3))
      assert_not_held(render(view))

      assert_held(hold(view))
      html = batch(view, put_items!(4..6))

      assert message_topics(html) == topics(3..1//-1)
      assert_held(html)
    end

    test "is not empty after a resync" do
      view = open_held()
      html = resync(view)

      assert message_topics(html) == topics(3..1//-1)
      assert_held(html)
    end

    test "is not empty after the resync of a mailbox overload" do
      view = open_held()
      select(view, "telemetry/n1")
      last = put_item!("telemetry/n1", "last-message")

      :ok = :sys.suspend(view.pid)
      for item <- put_items!(1..100) ++ [last], do: broadcast({:mqtt_lens, :batch, [item]})
      :ok = :sys.resume(view.pid)
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert message_topics(html) == topics(3..1//-1)
      assert_held(html)
      wait_until(fn -> root_count(render(view), "telemetry") == "100" end)
    end

    test "the detail and the tree stay live, with a batch and with a resync" do
      view = open_held()
      assert payload_text(select(view, "telemetry/n1")) == "x"

      html = batch(view, [put_item!("telemetry/n1", "from-batch"), put_item!("events/a", "x")])
      assert payload_text(html) == "from-batch"
      assert text(html, "#detail-count") =~ ~r/(?<!\d)2(?!\d)/
      wait_until(fn -> root_count(render(view), "events") == "1" end)

      put_item!("telemetry/n1", "from-resync")
      put_item!("events/b", "x")
      assert payload_text(resync(view)) == "from-resync"
      wait_until(fn -> root_count(render(view), "events") == "2" end)

      assert message_topics(render(view)) == topics(3..1//-1)
      assert_held(render(view))
    end

    test "the notices stay live" do
      put_test_env(:limits, %{Limits.load!(%{}) | max_topics: 5})
      view = open_held()
      assert count(render(view), "[data-notice='topic-limit']") == 0

      put_items!(4..5)
      # The page reads the state again in at most 5 s (topics_live_notice_test.exs).
      wait_until(fn -> count(render(view), "[data-notice='topic-limit']") == 1 end, 1_000)

      assert message_topics(render(view)) == topics(3..1//-1)
      assert_held(render(view))
    end

    test "a click on an entry shows its topic, and the list stays held" do
      view = open_held()
      batch(view, put_items!(4..6))

      html =
        view
        |> element("#message-list [phx-value-topic='telemetry/n2']")
        |> render_click()

      assert text(html, "#detail-topic") == "telemetry/n2"
      assert message_topics(html) == topics(3..1//-1)
      assert_held(html)
    end

    test "a second hold changes nothing" do
      view = open_held()
      settle_tree(view)
      before = stable(render(view))
      html = hold(view)
      assert stable(html) == before
      assert_held(html)
    end

    test "the text says that the list waits, in simple sentences" do
      text = text(render(open_held()), "[data-list-hold]")

      assert text =~ ~r/\blist\b/i
      assert text =~ ~r/\bwaits?\b/i
      refute text =~ ~r/['’]/u
      for sentence <- String.split(text, "."), do: assert(length(String.split(sentence)) <= 20)
    end
  end

  # --- criterion 3: the release --------------------------------------------------------------

  describe "release (criterion 3)" do
    # The list is a run of the newest messages 1..last, newest first, with no gap.
    defp assert_run(html, last) do
      shown = message_topics(html)
      assert shown == topics(last..1//-1) |> Enum.take(length(shown))
    end

    test "one click shows the new messages again" do
      view = open_held()
      batch(view, put_items!(4..6))

      html = click(view, "release")
      assert_not_held(html)
      assert_run(html, 6)

      html = batch(view, put_items!(7..8))
      assert Enum.take(message_topics(html), 2) == topics(8..7//-1)
      assert_run(html, 8)
      assert_not_held(html)
    end

    test "with no new message in the hold, the list also works" do
      view = open_held()
      html = click(view, "release")
      assert_not_held(html)
      assert_run(html, 3)

      html = batch(view, put_items!(4..4))
      assert hd(message_topics(html)) == "telemetry/n4"
      assert_run(html, 4)
    end

    test "after a resync in the hold, no message from before the resync shows" do
      view = open_held()
      # The new Store has none of the old messages.
      :ok = stop_supervised(Store)
      start_test_store()
      assert message_topics(resync(view)) == topics(3..1//-1)

      html = click(view, "release")
      assert_not_held(html)
      assert message_topics(html) == []

      new = put_item!("telemetry/after", "x")
      assert message_topics(batch(view, [new])) == ["telemetry/after"]
    end

    test "after many messages the list has at most 200 entries, and no hidden topic" do
      view = open_held()
      hidden = put_item!(@hidden, @hidden_payload)
      for chunk <- Enum.chunk_every(4..300, 50), do: batch(view, [hidden | put_items!(chunk)])

      click(view, "release")
      html = batch(view, [hidden | put_items!(301..310)])

      assert length(message_topics(html)) in 10..200
      assert_run(html, 310)
      refute html =~ "hidden-k9"
      refute html =~ @hidden_payload
    end

    test "with no hold it changes nothing" do
      view = open()
      batch(view, put_items!(1..3))
      settle_tree(view)
      before = stable(render(view))
      assert stable(render_hook(view, "release", %{})) == before
    end

    test "the list can be held again" do
      view = open_held()
      click(view, "release")
      batch(view, put_items!(4..5))
      held = message_topics(hold(view))
      assert "telemetry/n5" in held

      html = batch(view, put_items!(6..7))
      assert message_topics(html) == held
      assert_held(html)
    end
  end

  # --- the access rules -----------------------------------------------------------------------

  describe "the access rules in a hold" do
    test "a batch with only hidden topics reads nothing and changes nothing" do
      view = open_held()
      settle_tree(view)
      before = stable(render(view))
      hidden = put_item!(@hidden, @hidden_payload)

      calls =
        calls(view, Store, fn ->
          for _ <- 1..5, do: batch(view, [hidden])
          Process.sleep(50)
          _ = :sys.get_state(view.pid)
        end)

      # `Store.stats/0` is for the notices. It has no topic.
      assert Enum.reject(calls, &match?({Store, :stats, []}, &1)) == []
      assert stable(render(view)) == before
      assert_held(render(view))
    end

    test "a new view filter removes the hidden entries" do
      view = open()
      batch(view, [put_item!("telemetry/a", "x"), put_item!("events/a", "x")])
      hold(view)

      html = set_filter(view, "events/#")
      refute "telemetry/a" in message_topics(html)
      html = batch(view, [put_item!("telemetry/b", "x")])
      refute Enum.any?(message_topics(html), &String.starts_with?(&1, "telemetry/"))

      # The list works again, if the filter ended the hold or not.
      render_hook(view, "release", %{})
      html = batch(view, [put_item!("telemetry/c", "x"), put_item!("events/b", "x")])
      assert hd(message_topics(html)) == "events/b"
      refute Enum.any?(message_topics(html), &String.starts_with?(&1, "telemetry/"))
    end
  end

  # --- hold and Pause -------------------------------------------------------------------------

  describe "hold and Pause together" do
    test "a paused page shows only the resume button, and resume ends both" do
      view = open_held()
      select(view, "telemetry/n1")

      html = click(view, "pause")
      assert count(html, "[phx-click='resume']") == 1
      assert_not_held(html)

      html = batch(view, [put_item!("telemetry/n1", "while-paused")])
      assert message_topics(html) == topics(3..1//-1)
      assert payload_text(html) == "x"

      html = click(view, "resume")
      assert count(html, "[phx-click='pause']") == 1
      assert_not_held(html)
      assert message_topics(html) == []
      assert payload_text(html) == "while-paused"
      assert message_topics(batch(view, put_items!(4..4))) == ["telemetry/n4"]
    end

    test "a hold in a paused page does not show, and resume ends it" do
      view = open()
      batch(view, put_items!(1..3))
      settle_tree(view)
      before = stable(click(view, "pause"))
      log = capture_log(fn -> assert stable(hold(view)) == before end)
      refute log =~ "authz_denied"

      html = click(view, "resume")
      assert_not_held(html)
      assert message_topics(html) == []
      assert message_topics(batch(view, put_items!(4..4))) == ["telemetry/n4"]
    end

    test "a release does not end the pause" do
      view = open_held()
      click(view, "pause")
      html = render_hook(view, "release", %{})
      assert count(html, "[phx-click='resume']") == 1

      before = message_topics(html)
      refute "telemetry/n4" in before
      assert message_topics(batch(view, put_items!(4..4))) == before
      assert count(render(view), "[phx-click='resume']") == 1
    end

    test "Pause works after a release" do
      view = open_held()
      click(view, "release")
      batch(view, put_items!(4..4))
      before = message_topics(click(view, "pause"))
      assert "telemetry/n4" in before

      assert message_topics(batch(view, put_items!(5..5))) == before
      assert message_topics(click(view, "resume")) == []
    end
  end

  # --- criterion 5: the keyboard ------------------------------------------------------------------

  describe "the scroll area (criterion 5)" do
    test "has a tab stop and a label, in the static page and in the open page" do
      conn = logged_in_conn(create_session!(%{scope: scope(["telemetry/#"])}))

      for html <- [conn |> get("/") |> html_response(200), render(open())] do
        areas =
          for area <- query(html, "[tabindex='0']"),
              LazyHTML.attribute(area, "id") == ["message-list"] or
                not Enum.empty?(LazyHTML.query(area, "#message-list")),
              do: area

        assert [area] = areas, "no scroll area with tabindex 0 in: #{html}"
        assert label(html, area) =~ ~r/\p{L}{3}/u
      end
    end

    defp label(html, area) do
      case LazyHTML.attribute(area, "aria-labelledby") do
        [id] -> text(html, "##{id}")
        [] -> area |> LazyHTML.attribute("aria-label") |> Enum.join()
      end
    end
  end

  # --- criterion 6: memory and event limits ----------------------------------------------------------

  describe "the cost of a hold (criterion 6)" do
    test "the state of the page does not grow with the messages in the hold" do
      view = open_held()
      # The same topics again, so that the tree does not change.
      items = fn -> for _ <- 1..20, item <- put_items!(1..5), do: item end
      batch(view, items.())
      settle_tree(view)
      before = state_words(view)

      for _ <- 1..20, do: batch(view, items.())
      settle_tree(view)

      assert message_topics(render(view)) == topics(3..1//-1)
      # 2 000 messages. A kept `seq` with its list cell is at least two words.
      assert state_words(view) - before < 1_000
    end

    defp state_words(view), do: :erts_debug.flat_size(:sys.get_state(view.pid))

    test "hold and release count for the event limit" do
      view = open()
      batch(view, put_items!(1..3))
      clock = :atomics.new(1, [])
      now = fn -> :atomics.get(clock, 1) end
      put_test_env(LiveLimits, events_per_second: 3, clock: now)
      :atomics.put(clock, 1, 1_000_000)

      hold(view)
      render_hook(view, "release", %{})
      assert_held(hold(view))
      # The fourth event of the window is ignored.
      assert_held(render_hook(view, "release", %{}))

      :atomics.put(clock, 1, 1_002_000)
      assert_not_held(render_hook(view, "release", %{}))
    end

    test "a hold is a user event: it touches the session" do
      view = open()
      calls = calls(view, Sessions, fn -> hold(view) end)
      assert Enum.any?(calls, &match?({Sessions, :touch, [_token]}, &1))
      assert_held(render(view))
    end

    test "the allow-list has both events, with no parameter" do
      for {event, key} <- [{"hold", :hold}, {"release", :release}] do
        assert LiveEvents.check(event, %{}) == {:ok, key, %{}}
        # LiveView adds `value` to a click on a button.
        assert LiveEvents.check(event, %{"value" => ""}) == {:ok, key, %{}}

        for params <- [%{"topic" => "a/b"}, %{"evil" => "x"}, %{"value" => "", "x" => 1}, nil, []],
            do: assert({:error, _reason} = LiveEvents.check(event, params))
      end
    end

    test "a forged hold or release changes nothing and is logged with no value" do
      view = open_held()
      settle_tree(view)
      html = stable(render(view))

      for event <- ["hold", "release"] do
        log =
          capture_log(fn ->
            forged = render_hook(view, event, %{"topic" => "FORGED-MARKER"})
            assert stable(forged) == html
          end)

        assert log =~ "authz_denied"
        assert log =~ "event=#{event}"
        refute log =~ "FORGED-MARKER"
      end
    end
  end
end
