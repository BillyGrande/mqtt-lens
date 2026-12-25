defmodule MqttLensWeb.TopicsLiveResyncTest do
  @moduledoc """
  The cost of `{:mqtt_lens, :resync}` in `MqttLensWeb.TopicsLive` (ml-y05.35.2.3).

  Specs: architecture/resource-safety.md ("Process limits (T6, T8)"), features/routes.md
  ("TopicsLive"), architecture/supervision-tree.md ("Dispatcher").

  ## Contract

    * **Overload.** At each `:resync` (when not paused) the page calls
      `MqttLens.Dispatcher.overloaded?/0`, as it does for a batch. When it is `true`, the page
      calls `MqttLens.Dispatcher.drain/0` and does one resync. It does not read the topics of
      the dropped batches. All other messages, for example the waiting user events, stay in the
      mailbox and run.
    * **Detail.** A resync reads `Store.last/1` of the selected topic, after
      `Authz.visible?/2`. When the entry is the same as the entry that the page shows, the page
      does not make the payload view again: it calls no view function of `MqttLens.Display`
      (`json/2`, `text/2`, `hex/2`, `view/2`). This is true for each resync: from the
      Dispatcher, from an overload and from `resume`.
    * An entry with a new `seq` is a change, also with the same payload. An entry with the same
      `seq` is a change when the Store evicted its payload.
    * The number of messages (`#detail-count`) is not a part of the entry. The Store writes the
      entry before it writes the count, so a page can read a new entry with the old count. Each
      resync shows the count of the Store, also when the entry is the same.
    * The list, the hold and the tree do not depend on the detail: a resync with the same entry
      makes the list empty and updates the tree.
    * A paused page takes and drops `:resync`. It reads no topic and does no overload check.

  ## How the tests measure

  The tests count calls in the process of the page with a trace. No test has a time limit for
  the work of the page. `:sys.suspend/1` stops the page, as a slow page does, so that the
  messages wait in its mailbox (as in `topics_live_resource_test.exs`).

  ## Not fixed by these tests

  If a batch with the selected topic, or a second `select_topic` of the same topic, makes the
  view again when the entry did not change.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Authz
  alias MqttLens.Dispatcher
  alias MqttLens.Display
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @resync {:mqtt_lens, :resync}
  @selected "sel/topic"

  setup do
    put_test_env(LiveLimits, events_per_second: 100_000)
    put_test_env(TopicsLive, tree_interval_ms: 10)
    start_test_sessions()
    start_test_store()
    :ok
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
    token = create_session!(%{scope: scope(["#"], ["hidden-zone/#"])})
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    view
  end

  # A page that shows the topic @selected with `payload`.
  defp open_selected(payload, view_name \\ "text") do
    put_item!(@selected, payload)
    view = open()
    select(view, @selected)
    set_view(view, view_name)
    view
  end

  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_view(view, name), do: render_click(view, "set_view", %{"view" => name})
  defp click(view, event), do: view |> element("[phx-click='#{event}']") |> render_click()

  defp put_item!(topic, payload, opts \\ []),
    do: {topic, put_message!(topic, payload, opts).seq}

  defp broadcast(message),
    do: :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)

  defp batch(view, items), do: server_message(view, {:mqtt_lens, :batch, items})
  defp resync(view), do: server_message(view, @resync)

  # Returns the render after the page handled the message.
  defp server_message(view, message) do
    broadcast(message)
    sync(view)
    render(view)
  end

  defp sync(view), do: :sys.get_state(view.pid)

  defp queue_len(view) do
    {:message_queue_len, n} = Process.info(view.pid, :message_queue_len)
    n
  end

  # Broadcasts the messages while the page does not run. Returns the length of the mailbox
  # before the page runs again. After the call the page handled all of them.
  defp broadcast_while_busy(view, messages) do
    :ok = :sys.suspend(view.pid)
    Enum.each(messages, &broadcast/1)
    queued = queue_len(view)
    :ok = :sys.resume(view.pid)
    sync(view)
    queued
  end

  # Starts a user event while the page does not run. Returns when the event is in the mailbox.
  defp start_event(view, event, params) do
    before = queue_len(view)
    task = Task.async(fn -> render_click(view, event, params) end)
    wait_until(fn -> queue_len(view) > before end)
    task
  end

  defp wait_until(fun, tries \\ 1_000) do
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
  defp present?(html, selector), do: not Enum.empty?(query(html, selector))

  defp text(html, selector) do
    found = query(html, selector)
    assert Enum.count(found) == 1, "expected one #{selector} in: #{html}"
    found |> LazyHTML.text() |> String.trim()
  end

  defp payload_text(html), do: text(html, "#detail-payload")

  defp detail_count(html) do
    assert [[digits]] = Regex.scan(~r/\d+/, text(html, "#detail-count"))
    String.to_integer(digits)
  end

  defp message_topics(html) do
    assert present?(html, "#message-list"), "expected #message-list in: #{html}"

    for topic <- query(html, "#message-list > [data-message] [data-message-topic]"),
        do: topic |> LazyHTML.text() |> String.trim()
  end

  defp root_count(html, node) do
    html
    |> query("#topic-tree [data-tree-node='#{node}'] [data-tree-count]")
    |> LazyHTML.text()
    |> String.trim()
  end

  # --- helpers: trace ----------------------------------------------------------------

  @traced [
    {Dispatcher, :overloaded?, 0},
    {Dispatcher, :drain, 0},
    {Authz, :visible?, 2},
    {Store, :_, :_},
    {Display, :json, 2},
    {Display, :text, 2},
    {Display, :hex, 2},
    {Display, :view, 2}
  ]

  # The calls of @traced in the process of the page while `fun` runs, in order.
  defp calls(view, fun) do
    session = :trace.session_create(:topics_live_resync_probe, self(), [])

    try do
      for {module, _fun, _arity} = mfa <- @traced do
        {:module, ^module} = Code.ensure_loaded(module)
        assert :trace.function(session, mfa, true, [:local]) > 0, "no #{inspect(mfa)}"
      end

      :trace.process(session, view.pid, true, [:call])
      fun.()
      pid = view.pid
      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 5_000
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

  defp helper_calls(calls, fun), do: Enum.count(calls, &match?({Dispatcher, ^fun, []}, &1))
  defp view_builds(calls), do: for({Display, fun, _args} <- calls, do: fun)

  defp topic_reads(calls),
    do: for({Store, fun, [topic]} <- calls, fun in [:last, :history, :count], do: topic)

  # One resync with a selected topic reads its last entry one time.
  defp resyncs(calls), do: Enum.count(calls, &match?({Store, :last, [@selected]}, &1))

  # --- criterion 1: overload ------------------------------------------------------------

  describe "mailbox overload at a resync (criterion 1)" do
    test "more than 50 waiting resyncs are dropped and the page does one resync" do
      view = open_selected("first-message")
      assert message_topics(batch(view, [put_item!("old/topic", "x")])) == ["old/topic"]
      put_item!(@selected, "last-message")
      put_item!("new/topic", "x")

      calls =
        calls(view, fn ->
          assert broadcast_while_busy(view, List.duplicate(@resync, 100)) > 50
        end)

      assert helper_calls(calls, :overloaded?) >= 1
      assert helper_calls(calls, :drain) == 1
      assert resyncs(calls) == 1

      html = render(view)
      assert payload_text(html) == "last-message"
      assert message_topics(html) == []
      wait_until(fn -> root_count(render(view), "new") == "1" end)
    end

    test "waiting batches behind a resync are dropped too, and their topics are not read" do
      view = open_selected("first-message")
      items = for n <- 1..60, do: put_item!("flood/n#{n}", "x")
      hidden = put_item!("hidden-zone/a", "HIDDEN-PAYLOAD-4711")
      batches = for item <- items ++ [hidden], do: {:mqtt_lens, :batch, [item]}

      calls =
        calls(view, fn ->
          messages = [@resync | Enum.intersperse(batches, @resync)]
          assert broadcast_while_busy(view, messages) > 50
        end)

      assert helper_calls(calls, :drain) == 1
      assert resyncs(calls) == 1
      assert Enum.uniq(topic_reads(calls)) == [@selected]

      wait_until(fn -> root_count(render(view), "flood") == "60" end)
      html = render(view)
      assert message_topics(html) == []
      refute html =~ "HIDDEN-PAYLOAD-4711"
      refute html =~ "hidden-zone"
    end

    test "the waiting user events stay in the queue and run" do
      view = open_selected(~s({"n":1}))
      {:ok, shown} = Display.hex(~s({"n":1}))

      calls =
        calls(view, fn ->
          :ok = :sys.suspend(view.pid)
          for _ <- 1..60, do: broadcast(@resync)
          first = start_event(view, "set_view", %{"view" => "hex"})
          for _ <- 1..20, do: broadcast(@resync)
          second = start_event(view, "expand_node", %{"node" => "sel"})
          :ok = :sys.resume(view.pid)
          Task.await_many([first, second], 30_000)
          sync(view)
        end)

      assert helper_calls(calls, :drain) == 1
      assert resyncs(calls) == 1

      html = render(view)
      assert payload_text(html) == String.trim(shown.data)
      assert root_count(html, @selected) == "1"
    end

    test "a few waiting resyncs are not an overload" do
      view = open_selected("first-message")

      calls =
        calls(view, fn ->
          assert broadcast_while_busy(view, List.duplicate(@resync, 20)) in 20..50
        end)

      assert helper_calls(calls, :overloaded?) >= 1
      assert helper_calls(calls, :drain) == 0
    end

    test "a held list does not change, and the detail and the tree stay live" do
      view = open_selected("first-message")
      batch(view, [put_item!("old/topic", "x")])
      render_hook(view, "hold", %{})
      put_item!(@selected, "last-message")
      put_item!("new/topic", "x")

      calls = calls(view, fn -> broadcast_while_busy(view, List.duplicate(@resync, 100)) end)
      assert helper_calls(calls, :drain) == 1

      html = render(view)
      assert message_topics(html) == ["old/topic"]
      assert present?(html, "[data-list-hold]")
      assert payload_text(html) == "last-message"
      wait_until(fn -> root_count(render(view), "new") == "1" end)

      # The page missed a change, so the list starts again.
      assert message_topics(click(view, "release")) == []
    end
  end

  # --- criterion 2: the detail ------------------------------------------------------------

  describe "detail with the same entry (criterion 2)" do
    for name <- ["text", "json", "hex"] do
      test "a resync does not make the #{name} view again" do
        view = open_selected(~s({"n":1}), unquote(name))
        before = payload_text(render(view))

        calls =
          calls(view, fn ->
            for _ <- 1..4, do: assert(payload_text(resync(view)) == before)
          end)

        # Self-check: the page did the resyncs, with the access check first.
        assert resyncs(calls) == 4
        check = Enum.find_index(calls, &match?({Authz, :visible?, [_scope, @selected]}, &1))
        read = Enum.find_index(calls, &match?({Store, _fun, [@selected]}, &1))
        assert is_integer(check) and check < read

        assert view_builds(calls) == []
      end
    end

    test "the resync of an overload and of resume does not make the view again" do
      view = open_selected(~s({"n":1}), "json")
      batches = for n <- 1..100, do: {:mqtt_lens, :batch, [put_item!("flood/n#{n}", "x")]}

      calls =
        calls(view, fn ->
          broadcast_while_busy(view, batches)
          click(view, "pause")
          click(view, "resume")
        end)

      assert resyncs(calls) == 2
      assert view_builds(calls) == []
      assert payload_text(render(view)) =~ ~s("n": 1)
    end

    test "the list becomes empty and the tree gets the new topics" do
      view = open_selected("first-message")
      assert message_topics(batch(view, [put_item!("old/topic", "x")])) == ["old/topic"]
      put_item!("new/topic", "x")

      html = resync(view)
      assert message_topics(html) == []
      assert payload_text(html) == "first-message"
      wait_until(fn -> root_count(render(view), "new") == "1" end)
    end

    test "a new view after a resync shows the entry in that view" do
      view = open_selected(~s({"n":1}), "json")
      resync(view)
      {:ok, hex} = Display.hex(~s({"n":1}))

      assert payload_text(set_view(view, "hex")) == String.trim(hex.data)
      assert payload_text(resync(view)) == String.trim(hex.data)
    end

    test "the count of the messages is the count of the Store" do
      view = open_selected("first-message")
      put_item!(@selected, "second-message")

      # The state between the two writes of the Store: the new entry with the old count.
      set_stored_count(1)
      html = resync(view)
      assert payload_text(html) == "second-message"
      assert detail_count(html) == 1

      set_stored_count(2)
      assert detail_count(resync(view)) == 2
    end
  end

  # Only the Store process can write its table of the topics. The last field is the count.
  defp set_stored_count(count) do
    :sys.replace_state(Store, fn state ->
      [row] = :ets.lookup(Store.Topics, @selected)
      :ets.insert(Store.Topics, put_elem(row, tuple_size(row) - 1, count))
      state
    end)

    assert Store.count(@selected) == count
  end

  describe "detail with a changed entry (criterion 2)" do
    test "a new message shows, and its view is made one time" do
      view = open_selected(~s({"n":1}), "json")
      put_item!(@selected, ~s({"n":2}))

      calls = calls(view, fn -> for _ <- 1..4, do: resync(view) end)

      assert view_builds(calls) == [:json]
      html = render(view)
      assert payload_text(html) =~ ~s("n": 2)
      assert detail_count(html) == 2
    end

    test "a new message with the same payload shows its own data" do
      view = open_selected("same-payload")
      put_item!(@selected, "same-payload", qos: 2, retain: true)
      entry = Store.last(@selected)

      html = resync(view)
      assert payload_text(html) == "same-payload"
      assert text(html, "#detail-qos") =~ "2"
      assert present?(html, "#detail-retain[data-retain='true']")
      assert detail_count(html) == 2
      assert [time] = html |> query("#detail-received-at") |> LazyHTML.attribute("datetime")
      assert {:ok, time, 0} = DateTime.from_iso8601(time)
      assert DateTime.to_unix(time, :millisecond) == entry.received_at
    end

    test "an entry with the same seq that lost its payload shows the evicted state" do
      :ok = stop_supervised(Store)
      start_test_store(small_store_opts())
      view = open_selected("payload-to-evict")
      before = Store.last(@selected)

      evicted = fill_until_evicted!(@selected, "fill")
      assert evicted.seq == before.seq

      html = resync(view)
      assert present?(html, "#detail-evicted")
      refute present?(html, "#detail-payload")
      refute html =~ "payload-to-evict"

      # A new message has a payload again.
      put_item!(@selected, "after-evict")
      html = resync(view)
      assert payload_text(html) == "after-evict"
      refute present?(html, "#detail-evicted")
    end

    test "a topic that is no longer in the Store shows \"not found\"" do
      view = open_selected("old-message")
      :ok = stop_supervised(Store)
      start_test_store()

      for _ <- 1..2 do
        html = resync(view)
        assert present?(html, "#topic-not-found")
        refute html =~ "old-message"
      end
    end
  end

  # --- criterion 3: pause ---------------------------------------------------------------------

  describe "while paused (criterion 3)" do
    test "the page takes and drops the resyncs, with no read and no overload check" do
      view = open_selected("first-message")
      batch(view, [put_item!("old/topic", "x")])
      click(view, "pause")
      put_item!(@selected, "last-message")

      calls =
        calls(view, fn ->
          assert broadcast_while_busy(view, List.duplicate(@resync, 100)) > 50
          wait_until(fn -> queue_len(view) == 0 end)
        end)

      assert topic_reads(calls) == []
      assert view_builds(calls) == []
      assert helper_calls(calls, :overloaded?) == 0
      assert helper_calls(calls, :drain) == 0

      html = render(view)
      assert message_topics(html) == ["old/topic"]
      assert payload_text(html) == "first-message"

      html = click(view, "resume")
      assert message_topics(html) == []
      assert payload_text(html) == "last-message"
    end
  end
end
