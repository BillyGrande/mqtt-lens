defmodule MqttLensWeb.TopicsLiveAuthzTest do
  @moduledoc """
  Events of `MqttLensWeb.TopicsLive` with forbidden, forged, unknown and long parameters
  (ml-dek.7, criteria 3 to 5), and the message list after `set_filter`.

  Specs: features/authorization.md ("LiveView event rule (T4)", "Where the check runs"),
  architecture/threat-model.md (T3, T4), architecture/testing.md (row "LiveView"). The
  elements are in the contracts of `topics_live_test.exs` and `topics_live_updates_test.exs`.

  ## Contract

    * No event with a forbidden topic or filter gives data of this topic: no topic level, no
      payload, no count and no message list entry. The filter input shows the text that the
      user sent. This is not data of the topic.
    * A forged event changes no assign and nothing in the render, and logs `authz_denied` one
      time with the `sub`. The log has no part of the parameters or of an unknown event name.
      The LiveView process stays the same process, and the next valid event works.
    * After `set_filter`, the message list has no entry of a topic that the new view scope
      hides (decision of ml-dek.4: `set_filter` makes the list empty).

  ## Raw frames

  A hostile client writes its own WebSocket frames. `render_hook/3` permits only a string as
  event name and only a map or a list as value. Thus some tests send the channel message to
  the LiveView process, as the socket transport does after it decodes the JSON.

  LiveView itself handles event names that start with `lv:`, before `handle_event/3`. They are
  not part of these tests.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, change the application env and change the global logger level.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @allow ["telemetry/#", "events/#"]
  @deny ["events/secrets/#"]
  # A deny filter, no allow filter, $SYS.
  @hidden ["events/secrets/hidden-k9", "internal-zone/hidden-q7", "$SYS/hidden-s3"]
  @hidden_nodes ["events/secrets", "internal-zone", "$SYS"]
  # 4 711 bytes: the size is also a mark of the hidden topics.
  @hidden_payload String.pad_trailing("HIDDEN-PAYLOAD", 4_711, "x")
  @hidden_markers ["secrets", "internal-zone", "$SYS", "hidden-", "HIDDEN-PAYLOAD", "4711"]
  # In each forged parameter and in each unknown event name that can hold it.
  @marker "FORGED-MARKER-8d2e"
  @max_bytes 1_024
  @short_interval 10

  setup do
    put_test_env(LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    put_test_env(TopicsLive, tree_interval_ms: @short_interval)

    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    start_test_sessions(max_per_sub: 1_000)
    start_test_store()

    put_message!("telemetry/temp", ~s|{"visible":"temp"}|)
    put_message!("events/login", ~s|{"visible":"login"}|)
    for topic <- @hidden, do: put_message!(topic, @hidden_payload)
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

  # --- helpers: LiveView -----------------------------------------------------------------

  defp open do
    conn = logged_in_conn(create_session!(%{scope: scope(@allow, @deny)}))
    {:ok, view, _html} = live(conn, "/")
    view
  end

  defp send_event(view, event, params), do: render_hook(view, event, params)
  defp select(view, topic), do: send_event(view, "select_topic", %{"topic" => topic})
  defp expand(view, node), do: send_event(view, "expand_node", %{"node" => node})
  defp set_filter(view, filter), do: send_event(view, "set_filter", %{"filter" => filter})
  defp set_view(view, name), do: send_event(view, "set_view", %{"view" => name})

  # Stores one message for each topic and broadcasts them in one batch.
  defp batch(view, topics, payload) do
    items = for topic <- topics, do: {topic, put_message!(topic, payload).seq}
    message = {:mqtt_lens, :batch, items}
    :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  # Waits for the end of the tree interval.
  defp settle(view) do
    Process.sleep(5 * @short_interval)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  # A channel message with an event, as the socket transport sends it.
  defp push_frame(view, payload) do
    send(view.pid, %Phoenix.Socket.Message{
      topic: "lv:" <> view.id,
      event: "event",
      ref: "forged",
      join_ref: "0",
      payload: Map.put_new(payload, "type", "click")
    })
  end

  # The assigns in the process. The render of the test client could miss a change.
  defp assigns(view) do
    :sys.get_state(view.pid).socket.assigns |> Map.drop([:__changed__])
  end

  # --- helpers: HTML ---------------------------------------------------------------------

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp present?(html, selector), do: not Enum.empty?(query(html, selector))
  defp nodes(html), do: html |> query("[data-tree-node]") |> LazyHTML.attribute("data-tree-node")

  defp message_topics(html),
    do: html |> query("#message-list [data-message-topic]") |> Enum.map(&LazyHTML.text/1)

  # The page in a form that two renders can be compared: with no wrapper (only `render/1` of
  # the test client adds it) and no CSRF token (it is masked again in each render).
  defp stable(html) do
    page = query(html, ".topics-page")
    assert Enum.count(page) == 1
    Regex.replace(~r/<input[^>]*name="_csrf_token"[^>]*>/, LazyHTML.to_html(page), "")
  end

  # Without the filter input, which shows the text of the user.
  defp without_filter(html) do
    input = ~r/<input[^>]*name="filter"[^>]*>/
    assert [_one] = Regex.scan(input, html)
    Regex.replace(input, html, "")
  end

  defp assert_no_hidden(html) do
    html = html |> stable() |> without_filter()
    for marker <- @hidden_markers, do: refute(html =~ marker, "#{marker} is in: #{html}")
  end

  # --- criterion 3: forbidden topics and filters --------------------------------------------

  describe "an event with a forbidden topic gives no data of it (criterion 3):" do
    test "select_topic" do
      view = open()
      select(view, "telemetry/temp")
      missing = view |> select("telemetry/missing") |> stable()

      for topic <- @hidden do
        select(view, "telemetry/temp")
        html = select(view, topic)
        assert_no_hidden(html)
        refute html =~ "visible"
        assert stable(html) == missing

        # A new message of the topic changes nothing.
        batch(view, [topic], @hidden_payload)
        assert view |> settle() |> stable() == missing
      end
    end

    test "expand_node" do
      view = open()
      # Also below a node that the user can see and that is open.
      expand(view, "events")
      before = render(view)
      assert Enum.sort(nodes(before)) == ["events", "events/login", "telemetry"]

      for node <- @hidden_nodes ++ @hidden do
        html = expand(view, node)
        assert_no_hidden(html)
        assert stable(html) == stable(before)
      end

      batch(view, @hidden, @hidden_payload)
      assert view |> settle() |> stable() == stable(before)
    end

    test "set_filter" do
      view = open()
      for node <- ["events", "telemetry"], do: expand(view, node)
      filters = ["#", "+/+", "$SYS/#", "$SYS/+", "events/secrets/#", "internal-zone/#"]

      for filter <- filters ++ @hidden do
        assert_no_hidden(set_filter(view, filter))
        for topic <- @hidden, do: assert_no_hidden(select(view, topic))
        assert_no_hidden(batch(view, @hidden, @hidden_payload))

        html = settle(view)
        assert_no_hidden(html)
        assert nodes(html) -- ["events", "events/login", "telemetry", "telemetry/temp"] == []
        assert message_topics(html) == []
      end

      # Self-check: the last filter matches only a hidden topic, the first one matches all.
      assert nodes(render(view)) == []
      assert length(nodes(set_filter(view, "#"))) == 4
    end

    test "set_view" do
      view = open()

      for topic <- @hidden, name <- ["text", "json", "hex"] do
        select(view, topic)
        html = set_view(view, name)
        assert_no_hidden(html)
        # The hex form of "HIDDEN".
        refute html =~ "48 49 44 44 45 4e"
        assert present?(html, "#topic-not-found")

        before = stable(html)
        assert stable(send_event(view, "set_view", %{"view" => topic})) == before
        assert stable(send_event(view, "set_view", %{"view" => name, "topic" => topic})) == before
      end
    end

    test "pause" do
      view = open()

      for topic <- @hidden do
        # A pause with a topic is not a valid event, so the page is not paused.
        html = send_event(view, "pause", %{"topic" => topic})
        assert_no_hidden(html)
        assert present?(html, "[phx-click='pause']")
      end

      html = send_event(view, "pause", %{})
      assert present?(html, "[phx-click='resume']")
      assert_no_hidden(batch(view, @hidden, @hidden_payload))
      for topic <- @hidden, do: assert_no_hidden(select(view, topic))
      assert_no_hidden(settle(view))
    end

    test "resume" do
      view = open()
      send_event(view, "pause", %{})

      for topic <- @hidden do
        html = send_event(view, "resume", %{"topic" => topic})
        assert_no_hidden(html)
        assert present?(html, "[phx-click='resume']")

        select(view, topic)
        batch(view, @hidden, @hidden_payload)
        html = send_event(view, "resume", %{})
        assert_no_hidden(html)
        assert present?(html, "#topic-not-found")
        assert_no_hidden(settle(view))
        send_event(view, "pause", %{})
      end
    end
  end

  # --- criteria 4 and 5: forged events ----------------------------------------------------

  # Each event with parameters that would change the page of `prepared/1`.
  @valid [
    {"select_topic", %{"topic" => "events/login"}},
    {"expand_node", %{"node" => "events"}},
    {"set_filter", %{"filter" => "events/#"}},
    {"set_view", %{"view" => "hex"}},
    {"pause", %{}},
    {"resume", %{}}
  ]

  @unknown_names [
    "publish",
    "delete_topic",
    "select_topic ",
    "SELECT_TOPIC",
    "select_topic\0",
    "tree_tick",
    "Elixir.System",
    "",
    @marker <> "<script>alert(1)</script>",
    @marker <> String.duplicate("n", 100_000)
  ]

  # Not strings. JSON has no other types.
  @not_strings [
    nil,
    true,
    0,
    -1.5,
    [],
    ["events/login"],
    %{},
    %{"topic" => "events/login", "x" => @marker},
    %{"a" => %{"b" => %{"c" => [%{"d" => @marker}]}}}
  ]

  # A page where each event can change something: a selected topic, the JSON view, an open
  # node, a filter and one list entry. `resume` needs a page that is paused.
  defp prepared(event) do
    view = open()
    set_filter(view, "+/+")
    expand(view, "telemetry")
    select(view, "telemetry/temp")
    set_view(view, "json")
    batch(view, ["telemetry/temp"], ~s|{"visible":"new"}|)
    if event == "resume", do: send_event(view, "pause", %{})
    html = settle(view)
    assert message_topics(html) == ["telemetry/temp"]
    assert present?(html, "#detail-payload")
    view
  end

  # Sends one forged event with `fun`. It must change nothing and log one line.
  defp assert_ignored(view, name, fun) do
    before = {assigns(view), stable(render(view))}

    {_result, log} =
      with_log(fn ->
        fun.()
        # The process handled the event before it answers.
        _ = :sys.get_state(view.pid)
      end)

    assert Process.alive?(view.pid), "the LiveView stopped: #{name}"
    assert {assigns(view), stable(render(view))} == before, "the page changed: #{name}"
    assert [_one] = Regex.scan(~r/authz_denied/, log), "not one authz_denied: #{name}: #{log}"
    assert log =~ "user-1"
    refute log =~ "FORGED-MARKER", "a parameter or a name is in the log: #{name}"
    refute log =~ "events/login", "a parameter is in the log: #{name}"
  end

  defp assert_forged(view, event, params) do
    name = String.slice("#{event} #{inspect(params)}", 0, 200)
    assert_ignored(view, name, fn -> send_event(view, event, params) end)
  end

  # The page is not broken: the valid form of the event changes it.
  defp assert_still_works(view, event, params) do
    before = assigns(view)
    send_event(view, event, params)
    assert Process.alive?(view.pid)
    assert assigns(view) != before, "the valid #{event} has no effect (self-check)"
  end

  describe "a forged event is ignored and logged, and the LiveView stays alive (criteria 4, 5):" do
    test "unknown event names" do
      view = prepared("select_topic")
      params = [%{}, %{"topic" => "events/login"}, %{"filter" => "", "x" => @marker}]

      for name <- @unknown_names, params <- params, do: assert_forged(view, name, params)

      assert_still_works(view, "select_topic", %{"topic" => "events/login"})
    end

    for {event, params} <- @valid do
      @event event
      @params params

      test "#{event} with extra keys" do
        view = prepared(@event)

        for key <- ["x", "scope", "view_scope", "sub", "__struct__", "TOPIC", @marker, ""],
            value <- [@marker, %{"allow" => ["#"]}] do
          assert_forged(view, @event, Map.put(@params, key, value))
        end

        # The key of a different event.
        for {_event, other} <- @valid, other != @params, other != %{} do
          assert_forged(view, @event, Map.merge(@params, other))
        end

        assert_still_works(view, @event, @params)
      end

      test "#{event} with nested maps" do
        view = prepared(@event)
        nested = %{"params" => @params, "x" => %{"y" => [%{"z" => @marker}]}}

        for params <- [nested, Map.merge(nested, @params), %{@event => @params}],
            do: assert_forged(view, @event, params)

        assert_still_works(view, @event, @params)
      end

      test "#{event} in a raw frame with a value that is not a map" do
        view = prepared(@event)

        for value <- [nil, true, 1, 1.5, "events/login", [], ["events/login"], [@params]],
            type <- ["click", "hook", @marker] do
          frame = %{"event" => @event, "type" => type, "value" => value}
          assert_ignored(view, inspect(frame), fn -> push_frame(view, frame) end)
        end

        assert_still_works(view, @event, @params)
      end
    end

    for {event, params} <- @valid, [key] <- [Map.keys(params)] do
      @event event
      @params params
      @key key

      test "#{event} with values that are not strings" do
        view = prepared(@event)

        for value <- @not_strings, do: assert_forged(view, @event, %{@key => value})
        assert_forged(view, @event, %{})

        assert_still_works(view, @event, @params)
      end

      test "#{event} with values above 1 024 bytes" do
        # The topic exists and is visible, so only the length stops the event.
        long = "events/" <> String.duplicate("a", @max_bytes + 1 - byte_size("events/"))
        assert byte_size(long) == @max_bytes + 1
        put_message!(long, "long")
        put_message!(long <> "/below", "long")
        view = prepared(@event)

        # 1 026 bytes, but only 513 characters.
        wide = String.duplicate("é", 513)

        for value <- [long, wide, @marker <> String.duplicate("a", 1_000_000)],
            do: assert_forged(view, @event, %{@key => value})

        assert_still_works(view, @event, @params)
      end

      test "#{event} with a string that is not valid UTF-8" do
        view = prepared(@event)

        for value <- [<<0xFF>>, @params[@key] <> <<0xE2, 0x82>>],
            do: assert_forged(view, @event, %{@key => value})

        assert_still_works(view, @event, @params)
      end
    end

    test "raw frames with an event name that is not a string" do
      view = prepared("select_topic")

      for name <- [nil, true, 7, [], ["select_topic"], %{"select_topic" => @marker}] do
        frame = %{"event" => name, "value" => %{"topic" => "events/login"}}
        assert_ignored(view, inspect(frame), fn -> push_frame(view, frame) end)
      end

      assert_still_works(view, "select_topic", %{"topic" => "events/login"})
    end

    test "raw form frames with nested, repeated and extra fields" do
      view = prepared("set_filter")
      long = String.duplicate("a", @max_bytes + 1)

      for {query, extra} <- [
            {"", %{}},
            {"filter[a]=events", %{}},
            {"filter[]=events", %{}},
            {"filter[a][b][c]=#{@marker}", %{}},
            {"filter=events&scope[allow][]=%23", %{}},
            {"filter=events&x=#{@marker}", %{}},
            {"filter=#{long}", %{}},
            {"filter=events", %{"meta" => %{"scope" => @marker}}}
          ] do
        frame = %{"event" => "set_filter", "type" => "form", "value" => query}
        frame = Map.merge(frame, extra)
        name = String.slice(inspect(frame), 0, 200)
        assert_ignored(view, name, fn -> push_frame(view, frame) end)
      end

      # Self-check: a good form frame has an effect.
      before = assigns(view)
      frame = %{"event" => "set_filter", "type" => "form", "value" => "filter=events%2F%23"}
      push_frame(view, frame)
      assert assigns(view) != before
      assert assigns(view).filter == "events/#"
    end
  end

  # --- set_filter and the message list (decision of ml-dek.4) -------------------------------

  describe "set_filter and the message list" do
    test "no entry of a topic that the new view scope hides stays in the render" do
      view = open()
      html = batch(view, ["telemetry/temp", "events/login"], "x")
      assert Enum.sort(message_topics(html)) == ["events/login", "telemetry/temp"]

      html = set_filter(view, "events/#")
      refute "telemetry/temp" in message_topics(html)
      # Also not in an attribute, for example in phx-value-topic.
      refute html =~ "telemetry/temp"
      refute settle(view) =~ "telemetry/temp"

      # The next batch does not bring it back.
      html = batch(view, ["telemetry/temp", "events/login"], "x")
      assert "events/login" in message_topics(html)
      refute html =~ "telemetry/temp"
    end

    test "a new filter also removes the entries of the filter before it" do
      view = open()
      set_filter(view, "telemetry/#")
      assert message_topics(batch(view, ["telemetry/temp"], "x")) == ["telemetry/temp"]

      refute set_filter(view, "events/#") =~ "telemetry/temp"
    end

    test "while the page is paused, a new filter removes the entries too" do
      view = open()
      batch(view, ["telemetry/temp"], "x")
      html = send_event(view, "pause", %{})
      assert message_topics(html) == ["telemetry/temp"]

      refute set_filter(view, "events/#") =~ "telemetry/temp"
      refute send_event(view, "resume", %{}) =~ "telemetry/temp"
    end
  end
end
