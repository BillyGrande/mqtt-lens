defmodule MqttLensWeb.TopicsLiveUpdatesTest do
  @moduledoc """
  Tests of the live updates of `MqttLensWeb.TopicsLive` (ml-dek.4, criteria 1 to 5 and 8 to
  10). `topics_live_resource_test.exs` has the overload and the memory limits (criteria 6
  and 7, and the mailbox part of criterion 9).

  Specs: architecture/supervision-tree.md ("Data flow for one message", "Dispatcher"),
  features/authorization.md ("Where the check runs"), features/sessions.md (the idle timeout
  counts user events only). The contract of `topics_live_test.exs` (ml-dek.3) stays valid.

  ## Contract: messages

    * A connected mount calls `MqttLens.Dispatcher.subscribe/0` one time. The static render
      does not subscribe. The tests broadcast on `MqttLens.PubSub`, topic
      `"mqtt_lens:messages"`, with the message forms of the Dispatcher.
    * For each item `{topic, seq}` of a batch, the LiveView calls `Authz.visible?/2` with the
      view scope (`scope`, narrowed with the view filter) before it calls a Store function
      with the topic. A batch with only hidden items causes no call of a Store function at
      all, also not `Store.topics/0` after the tree interval.
    * Each visible item gives one entry with the data of its own `seq`. Two messages of one
      topic in one batch give two entries. An item whose entry is no longer in the Store does
      not stop the LiveView.
    * When the selected topic is in a batch, the detail shows `Store.last/1`, in the view
      (text, JSON, hex) that the user selected.
    * `{:mqtt_lens, :resync}` reloads the tree and the detail from the Store and makes the
      message list empty. A selected topic that is no longer in the Store shows
      `#topic-not-found`.
    * `pause`: batches and `:resync` do not change the message list and the detail, and cause
      no Store read of a topic. User events still work. `resume` does a resync.
    * No server message calls a function of `MqttLens.Auth.Sessions`. (The periodic check of
      `MqttLensWeb.Auth` is the exception. It does not run in these tests.)

  ## Contract: tree interval

  `config :mqtt_lens, MqttLensWeb.TopicsLive, tree_interval_ms: 1_000` (default 1 000 ms),
  read at run time with `Application.get_env/3`. A batch with a visible item marks the tree as
  changed. The LiveView calls `Store.topics/0` for batches at most one time in each interval,
  and the tree shows the change at the latest at the end of the interval. The first batch can
  update the tree immediately or after the interval. The message list and the detail do not
  wait for the interval.

  ## Contract: elements

  | Selector | Element |
  |---|---|
  | `#message-list` | The stream container (`phx-update="stream"`). Always in the render, also when it is empty. |
  | `#message-list [data-message]` | One element for each entry, a direct child of the container. Newest first (`at: 0, limit: 200`), so the 200 newest entries stay. |
  | `[data-message-topic]` | In the entry. The text is `Display.sanitize(topic)`. |
  | `time[data-message-received-at]` | In the entry. `datetime` = `received_at` in ISO 8601, UTC. |
  | `[data-message-size]` | In the entry. The text has the original size as a decimal integer in bytes, with no separators. |
  | `[data-message-qos]` | In the entry. The text has the QoS digit. |
  | `[data-message-retain]` | In the entry. The attribute value is `"true"` or `"false"`. |
  | `[phx-click="pause"]` | One button, only when the page is not paused. |
  | `[phx-click="resume"]` | One button, only when the page is paused. |

  An entry has no payload. The raw topic is not in the list, except in the attribute
  `phx-value-topic`. There each CR is `"+"` (ml-ljf, `topics_live_cr_test.exs`).

  ## Not fixed by these tests

  The tree while paused, the entries that are in the list already when `set_filter` hides
  their topic, a "not found" selection whose topic comes back, texts and CSS classes.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions`,
  `MqttLens.Store` and `MqttLens.Dispatcher`, and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz
  alias MqttLens.Dispatcher
  alias MqttLens.Display
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @dispatcher_topic "mqtt_lens:messages"
  @allow ["telemetry/#", "events/#"]
  @deny ["events/secrets/#"]
  # A deny filter, no allow filter, $SYS.
  @hidden ["events/secrets/hidden-k9", "internal-zone/hidden-q7", "$SYS/hidden-s3"]
  @hidden_payload "HIDDEN-PAYLOAD-4711"
  @hidden_markers ["secrets", "internal-zone", "$SYS", "hidden-", @hidden_payload]
  @short_interval 10
  # Longer than each test, so the interval does not end in the test.
  @long_interval 60_000

  setup do
    put_test_env(LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    set_interval(@short_interval)
    clock = start_test_sessions()
    start_test_store()
    %{clock: clock}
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

  defp default_scope, do: scope(@allow, @deny)

  defp open(scope \\ default_scope()) do
    {:ok, view, _html} = live(logged_in_conn(create_session!(%{scope: scope})), "/")
    view
  end

  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_filter(view, filter), do: render_submit(view, "set_filter", %{"filter" => filter})

  # Stores one message and returns its batch item.
  defp put_item!(topic, payload, opts \\ []) do
    entry = put_message!(topic, payload, opts)
    {topic, entry.seq}
  end

  defp broadcast(message),
    do: :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, @dispatcher_topic, message)

  # Broadcasts one batch. Returns the render after the LiveView handled it.
  defp batch(view, items), do: server_message(view, {:mqtt_lens, :batch, items})
  defp resync(view), do: server_message(view, {:mqtt_lens, :resync})

  defp server_message(view, message) do
    broadcast(message)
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

  # The CSRF token is masked again in each render of the form.
  defp stable(html), do: Regex.replace(~r/<input[^>]*name="_csrf_token"[^>]*>/, html, "")

  # --- helpers: HTML -----------------------------------------------------------------

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp present?(html, selector), do: not Enum.empty?(query(html, selector))

  defp text(html, selector) do
    found = query(html, selector)
    assert Enum.count(found) == 1, "expected one #{selector} in: #{html}"
    found |> LazyHTML.text() |> String.trim()
  end

  defp payload_text(html), do: text(html, "#topic-detail #detail-payload")

  # The entries of the message list, in the order of the render.
  defp messages(html) do
    assert present?(html, "#message-list"), "expected #message-list in: #{html}"
    for row <- query(html, "#message-list > [data-message]"), do: message(row)
  end

  defp message(row) do
    {:ok, time, 0} =
      row |> value("time[data-message-received-at]", "datetime") |> DateTime.from_iso8601()

    %{
      topic: row |> LazyHTML.query("[data-message-topic]") |> LazyHTML.text() |> String.trim(),
      time: DateTime.to_unix(time),
      size: integer(row, "[data-message-size]"),
      qos: integer(row, "[data-message-qos]"),
      retain: value(row, "[data-message-retain]", "data-message-retain")
    }
  end

  defp value(row, selector, name) do
    assert [value] = row |> LazyHTML.query(selector) |> LazyHTML.attribute(name)
    value
  end

  defp integer(row, selector) do
    text = row |> LazyHTML.query(selector) |> LazyHTML.text()
    assert [[digits]] = Regex.scan(~r/\d+/, text), "expected one integer in #{inspect(text)}"
    String.to_integer(digits)
  end

  defp message_topics(html), do: Enum.map(messages(html), & &1.topic)

  # node => count, for the nodes of the tree in the render.
  defp counts(html) do
    for row <- query(html, "#topic-tree [data-tree-node]"), into: %{} do
      [node] = LazyHTML.attribute(row, "data-tree-node")
      [count | _] = row |> LazyHTML.query("[data-tree-count]") |> Enum.map(&LazyHTML.text/1)
      {node, count |> String.trim() |> String.to_integer()}
    end
  end

  defp assert_no_hidden(html) do
    for marker <- @hidden_markers, do: refute(html =~ marker, "#{marker} is in: #{html}")
  end

  # --- helpers: trace ----------------------------------------------------------------

  # The calls of `mfas` in the LiveView process while `fun` runs, in order.
  defp calls(view, mfas, fun) do
    session = :trace.session_create(:topics_live_updates_probe, self(), [])

    try do
      for {module, _fun, _arity} = mfa <- mfas do
        {:module, ^module} = Code.ensure_loaded(module)
        assert :trace.function(session, mfa, true, [:local]) > 0, "no #{inspect(mfa)}"
      end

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

  @check_and_store [{Authz, :visible?, 2}, {Store, :_, :_}]

  defp store_calls(calls), do: for({Store, _fun, _args} = call <- calls, do: call)

  defp topic_reads(calls),
    do: for({Store, fun, [topic]} <- calls, fun in [:last, :history, :count], do: topic)

  defp tree_reads(calls), do: Enum.count(calls, &match?({Store, :topics, []}, &1))

  # --- criterion 1: the access check ---------------------------------------------------

  describe "each batch item is checked before it is used (criterion 1)" do
    test "a batch with only hidden topics reads nothing and changes nothing" do
      visible = put_item!("telemetry/temp", "visible-temp")
      view = open()
      select(view, "telemetry/temp")
      # Self-check: the LiveView handles batches.
      assert message_topics(batch(view, [visible])) == ["telemetry/temp"]
      # The tree update of the first batch is over before the trace starts.
      Process.sleep(5 * @short_interval)
      before = stable(render(view))

      items = for topic <- @hidden, do: put_item!(topic, @hidden_payload)

      calls =
        calls(view, @check_and_store, fn ->
          batch(view, items)
          # The end of the tree interval must not cause a read.
          Process.sleep(5 * @short_interval)
          _ = :sys.get_state(view.pid)
        end)

      for topic <- @hidden,
          do: assert(Enum.any?(calls, &match?({Authz, :visible?, [_scope, ^topic]}, &1)))

      assert store_calls(calls) == []
      assert stable(render(view)) == before
      assert_no_hidden(render(view))
    end

    test "in a mixed batch only the visible items are read and shown" do
      view = open()
      hidden = for topic <- @hidden, do: put_item!(topic, @hidden_payload)
      one = put_item!("telemetry/temp", "one")
      two = put_item!("events/login", "two")
      [h1, h2, h3] = hidden

      calls = calls(view, @check_and_store, fn -> batch(view, [h1, one, h2, two, h3]) end)

      assert Enum.sort(message_topics(render(view))) == ["events/login", "telemetry/temp"]
      assert calls |> topic_reads() |> Enum.uniq() |> Enum.sort() == [elem(two, 0), elem(one, 0)]

      for {topic, _seq} <- [one, two] do
        check = Enum.find_index(calls, &match?({Authz, :visible?, [_scope, ^topic]}, &1))
        read = Enum.find_index(calls, &match?({Store, _fun, [^topic | _]}, &1))
        assert is_integer(check) and check < read, "#{topic} was read before the check"
      end

      wait_until(fn -> counts(render(view)) == %{"events" => 1, "telemetry" => 1} end)
      assert_no_hidden(render(view))
    end

    test "the check uses the view filter, and a new filter replaces it" do
      temp = put_item!("telemetry/temp", "temp")
      login = put_item!("events/login", "login")
      view = open()
      set_filter(view, "events/#")

      calls =
        calls(view, @check_and_store, fn ->
          assert message_topics(batch(view, [temp, login])) == ["events/login"]
        end)

      scopes = for {Authz, :visible?, [scope, "telemetry/temp"]} <- calls, do: scope
      assert scopes != []
      assert Enum.all?(scopes, &(&1.view == ["events/#"]))
      refute "telemetry/temp" in topic_reads(calls)

      set_filter(view, "telemetry/#")
      assert "telemetry/temp" in message_topics(batch(view, [put_item!("telemetry/temp", "t2")]))
    end

    test "a selected topic that the filter hides stays \"not found\" in a batch and a resync" do
      put_item!("telemetry/temp", "first-temp")
      login = put_item!("events/login", "login")
      view = open()
      select(view, "telemetry/temp")
      set_filter(view, "events/#")
      temp = put_item!("telemetry/temp", "second-temp")

      calls =
        calls(view, @check_and_store, fn ->
          assert message_topics(batch(view, [temp, login])) == ["events/login"]
          assert messages(resync(view)) == []
        end)

      html = render(view)
      assert present?(html, "#topic-not-found")
      refute html =~ "-temp"
      refute "telemetry/temp" in topic_reads(calls)
    end

    test "a selected hidden topic gives no data when it is in a batch" do
      login = put_item!("events/login", "login")
      view = open()

      for topic <- @hidden do
        item = put_item!(topic, @hidden_payload)
        select(view, topic)
        html = batch(view, [item, login])
        assert Enum.uniq(message_topics(html)) == ["events/login"]
        assert present?(html, "#topic-not-found")
        assert_no_hidden(html)
      end
    end
  end

  # --- criterion 2: the message list -----------------------------------------------------

  describe "message list (criterion 2)" do
    test "an entry shows topic, received time, size, qos and retain, and no payload" do
      view = open()
      assert messages(render(view)) == []
      assert present?(render(view), "#message-list[phx-update='stream']")

      a = put_message!("telemetry/a", "payload-marker-a", retain: true, qos: 1)
      b = put_message!("telemetry/b", "payload-marker-bb", retain: false, qos: 2)
      html = batch(view, [{a.topic, a.seq}, {b.topic, b.seq}])

      expected =
        for {entry, retain} <- [{b, "false"}, {a, "true"}] do
          %{
            topic: entry.topic,
            time: div(entry.received_at, 1_000),
            size: entry.size,
            qos: entry.qos,
            retain: retain
          }
        end

      # Newest first.
      assert messages(html) == expected
      refute html =~ "payload-marker"
    end

    test "each message of one topic in one batch has its own entry" do
      view = open()
      items = for n <- 1..3, do: put_item!("telemetry/a", String.duplicate("x", n), qos: n - 1)

      html = batch(view, items)

      assert for(m <- messages(html), do: {m.topic, m.size, m.qos}) ==
               [{"telemetry/a", 3, 2}, {"telemetry/a", 2, 1}, {"telemetry/a", 1, 0}]
    end

    test "250 items in one batch give the 200 newest entries" do
      view = open()
      items = for n <- 1..250, do: put_item!("telemetry/n#{n}", "x")

      assert message_topics(batch(view, items)) == for(n <- 250..51//-1, do: "telemetry/n#{n}")
    end

    test "250 items in many batches give the 200 newest entries" do
      view = open()
      items = for n <- 1..250, do: put_item!("telemetry/n#{n}", "x")
      for chunk <- Enum.chunk_every(items, 25), do: batch(view, chunk)

      assert message_topics(render(view)) == for(n <- 250..51//-1, do: "telemetry/n#{n}")
    end

    test "an item whose entry is not in the Store does not stop the LiveView" do
      view = open()
      {topic, seq} = put_item!("telemetry/a", "x")
      batch(view, [{topic, seq + 1_000_000}, {"telemetry/not-stored", seq + 1_000_001}])

      assert "telemetry/b" in message_topics(batch(view, [put_item!("telemetry/b", "x")]))
    end

    test "the topic is sanitized and escaped" do
      topic = "telemetry/\u202Eevil\u0007<x-evil>"
      view = open()
      html = batch(view, [put_item!(topic, "x")])

      assert message_topics(html) == [Display.sanitize(topic)]
      refute present?(html, "x-evil")

      raw_names =
        for {name, value} <-
              html
              |> query("#message-list, #message-list *")
              |> LazyHTML.attributes()
              |> List.flatten(),
            value =~ ~r/[\x{202E}\x{0007}]/u,
            do: name

      assert raw_names -- ["phx-value-topic"] == []
    end

    test "messages from the real Dispatcher arrive in the list" do
      view = open()
      start_supervised!({Dispatcher, batch_interval_ms: 10})
      {topic, seq} = put_item!("telemetry/a", "x")
      {hidden, hidden_seq} = put_item!(hd(@hidden), @hidden_payload)
      Dispatcher.push(hidden, hidden_seq)
      Dispatcher.push(topic, seq)

      wait_until(fn -> message_topics(render(view)) == ["telemetry/a"] end)
      assert_no_hidden(render(view))
    end
  end

  # --- criterion 3: the detail -------------------------------------------------------------

  describe "detail of the selected topic (criterion 3)" do
    test "a batch with the selected topic shows the new last message" do
      # The detail does not wait for the tree interval.
      set_interval(@long_interval)
      put_item!("telemetry/a", "first-message", qos: 0)
      view = open()
      assert payload_text(select(view, "telemetry/a")) == "first-message"

      html = batch(view, [put_item!("telemetry/a", "second-message", qos: 2, retain: true)])

      assert text(html, "#detail-topic") == "telemetry/a"
      assert payload_text(html) == "second-message"
      assert text(html, "#detail-size") =~ ~r/(?<!\d)14(?!\d)/
      assert text(html, "#detail-qos") =~ "2"
      assert present?(html, "#detail-retain[data-retain='true']")
      refute html =~ "first-message"
    end

    test "the detail keeps the selected view" do
      put_item!("telemetry/a", ~s({"n":1}))
      view = open()
      select(view, "telemetry/a")
      render_click(view, "set_view", %{"view" => "hex"})
      {:ok, shown} = Display.hex(~s({"n":2}))

      html = batch(view, [put_item!("telemetry/a", ~s({"n":2}))])
      assert payload_text(html) == String.trim(shown.data)
    end

    test "a batch with other topics does not change the detail" do
      put_item!("telemetry/a", "message-of-a")
      view = open()
      select(view, "telemetry/a")

      html = batch(view, [put_item!("telemetry/b", "message-of-b")])

      assert message_topics(html) == ["telemetry/b"]
      assert text(html, "#detail-topic") == "telemetry/a"
      assert payload_text(html) == "message-of-a"
      refute html =~ "message-of-b"
    end
  end

  # --- criterion 4: the tree -----------------------------------------------------------------

  describe "tree (criterion 4)" do
    test "new visible topics and counts appear, also below an expanded node" do
      put_item!("telemetry/a", "x")
      view = open()
      render_click(view, "expand_node", %{"node" => "telemetry"})
      hidden = put_item!(hd(@hidden), @hidden_payload)

      batch(view, [put_item!("telemetry/b", "x"), hidden, put_item!("events/login", "x")])

      expected = %{"events" => 1, "telemetry" => 2, "telemetry/a" => 1, "telemetry/b" => 1}
      wait_until(fn -> counts(render(view)) == expected end)

      # A second change also arrives.
      batch(view, [put_item!("telemetry/c", "x")])
      wait_until(fn -> counts(render(view))["telemetry"] == 3 end)
      assert_no_hidden(render(view))
    end

    test "many batches in one interval read the topics at most one time" do
      set_interval(@long_interval)
      view = open()

      calls =
        calls(view, @check_and_store, fn ->
          for n <- 1..20, do: batch(view, [put_item!("telemetry/n#{n}", "x")])
        end)

      # The message list does not wait for the interval.
      assert length(messages(render(view))) == 20
      assert tree_reads(calls) <= 1
    end

    test "the last change in an interval is not lost" do
      set_interval(50)
      view = open()
      for n <- 1..20, do: batch(view, [put_item!("telemetry/n#{n}", "x")])

      wait_until(fn -> counts(render(view)) == %{"telemetry" => 20} end)
    end

    test "with no option the interval is not short" do
      set_interval(nil)
      Application.delete_env(:mqtt_lens, TopicsLive)
      view = open()

      calls =
        calls(view, @check_and_store, fn ->
          for n <- 1..4 do
            batch(view, [put_item!("telemetry/n#{n}", "x")])
            Process.sleep(30)
          end
        end)

      assert length(messages(render(view))) == 4
      assert tree_reads(calls) <= 1
    end
  end

  # --- criterion 5: resync ----------------------------------------------------------------------

  describe "resync (criterion 5)" do
    test "the tree and the detail come from the Store and the message list is empty" do
      item = put_item!("telemetry/a", "first-message")
      view = open()
      select(view, "telemetry/a")
      assert message_topics(batch(view, [item])) == ["telemetry/a"]

      # Changes with no batch.
      put_item!("telemetry/a", "second-message")
      put_item!("telemetry/b", "x")
      for topic <- @hidden, do: put_item!(topic, @hidden_payload)

      html = resync(view)
      assert messages(html) == []
      assert payload_text(html) == "second-message"
      wait_until(fn -> counts(render(view)) == %{"telemetry" => 2} end)
      assert_no_hidden(render(view))

      # The list works after the reset.
      assert message_topics(batch(view, [put_item!("telemetry/b", "x")])) == ["telemetry/b"]
    end

    test "after a restart of the Store and the Dispatcher the old data is gone" do
      item = put_item!("telemetry/a", "old-message")
      view = open()
      select(view, "telemetry/a")
      assert message_topics(batch(view, [item])) == ["telemetry/a"]

      :ok = stop_supervised(Store)
      start_test_store()
      # The Dispatcher broadcasts one resync at its start.
      start_supervised!(Dispatcher)

      wait_until(fn ->
        html = render(view)
        messages(html) == [] and counts(html) == %{} and present?(html, "#topic-not-found")
      end)

      refute render(view) =~ "old-message"
    end
  end

  # --- criterion 8: subscribe ----------------------------------------------------------------------

  describe "subscribe (criterion 8)" do
    test "only the connected mount subscribes, one time" do
      conn = logged_in_conn(create_session!(%{scope: default_scope()}))

      # The static render runs in the test process.
      conn = get(conn, "/")
      assert html_response(conn, 200) =~ "topic-tree"
      refute @dispatcher_topic in Registry.keys(MqttLens.PubSub, self())

      {:ok, view, _html} = live(conn)
      topics = Registry.keys(MqttLens.PubSub, view.pid)
      assert Enum.count(topics, &(&1 == @dispatcher_topic)) == 1
    end
  end

  # --- criterion 9: pause and resume ------------------------------------------------------------------

  describe "pause and resume (criterion 9)" do
    defp click(view, event), do: view |> element("[phx-click='#{event}']") |> render_click()

    test "the page shows the button for the other state" do
      view = open()
      assert present?(render(view), "[phx-click='pause']")
      refute present?(render(view), "[phx-click='resume']")

      html = click(view, "pause")
      assert present?(html, "[phx-click='resume']")
      refute present?(html, "[phx-click='pause']")

      html = click(view, "resume")
      assert present?(html, "[phx-click='pause']")
      refute present?(html, "[phx-click='resume']")
    end

    test "while paused, batches and resync do not change the list and the detail" do
      first = put_item!("telemetry/a", "first-message")
      view = open()
      select(view, "telemetry/a")
      batch(view, [first])
      before = messages(click(view, "pause"))
      assert length(before) == 1

      calls =
        calls(view, @check_and_store, fn ->
          html = batch(view, [put_item!("telemetry/a", "second-message")])
          assert messages(html) == before
          assert payload_text(html) == "first-message"

          html = resync(view)
          assert messages(html) == before
          assert payload_text(html) == "first-message"
        end)

      assert topic_reads(calls) == []
    end

    test "user events work while paused" do
      put_item!("telemetry/a", "message-of-a")
      put_item!("telemetry/b", "message-of-b")
      view = open()
      select(view, "telemetry/a")
      click(view, "pause")

      assert payload_text(select(view, "telemetry/b")) == "message-of-b"
    end

    test "resume reloads the tree and the detail, empties the list and starts the updates" do
      first = put_item!("telemetry/a", "first-message")
      view = open()
      select(view, "telemetry/a")
      batch(view, [first])
      click(view, "pause")

      batch(view, [
        put_item!("telemetry/a", "second-message"),
        put_item!("events/login", "x"),
        put_item!(hd(@hidden), @hidden_payload)
      ])

      html = click(view, "resume")
      assert messages(html) == []
      assert payload_text(html) == "second-message"
      wait_until(fn -> counts(render(view)) == %{"events" => 1, "telemetry" => 1} end)
      assert_no_hidden(render(view))

      html = batch(view, [put_item!("telemetry/a", "third-message")])
      assert message_topics(html) == ["telemetry/a"]
      assert payload_text(html) == "third-message"
    end
  end

  # --- criterion 10: the idle timeout -------------------------------------------------------------------

  describe "server messages and the session (criterion 10)" do
    test "batches and resync do not call Auth.Sessions" do
      first = put_item!("telemetry/a", "x")
      view = open()

      calls =
        calls(view, [{Sessions, :_, :_}], fn ->
          assert message_topics(batch(view, [first])) == ["telemetry/a"]
          assert messages(resync(view)) == []
          batch(view, [put_item!("telemetry/b", "x")])
          wait_until(fn -> counts(render(view)) == %{"telemetry" => 2} end)
        end)

      assert calls == []

      # Self-check of the trace: a user event touches the session.
      calls = calls(view, [{Sessions, :_, :_}], fn -> select(view, "telemetry/a") end)
      assert Enum.any?(calls, &match?({Sessions, :touch, [_token]}, &1))
    end

    test "a session with only server messages goes idle", %{clock: clock} do
      token = create_session!(%{scope: default_scope()})
      {:ok, view, _html} = live(logged_in_conn(token), "/")

      for minute <- [10, 20, 29] do
        set_time(clock, t0() + minute * 60_000)
        html = batch(view, [put_item!("telemetry/m#{minute}", "x")])
        assert "telemetry/m#{minute}" in message_topics(html)
      end

      set_time(clock, t0() + 31 * 60_000)
      assert {:error, _reason} = Sessions.lookup(token)
    end
  end
end
