defmodule MqttLensWeb.TopicsLiveTest do
  @moduledoc """
  Tests of `MqttLensWeb.TopicsLive`: the topic tree, the topic detail, the payload views and
  the view filter (ml-dek.3, criteria 1 to 9). Live updates, the message list and the
  message count are not part of this task.

  Specs: features/authorization.md ("Where the check runs", "LiveView event rule (T4)"),
  features/web-security.md ("Rendering untrusted content"), features/routes.md
  ("TopicsLive"), architecture/supervision-tree.md ("Store").

  ## Contract: scope and events

    * `mount/3` (static and connected) uses only the assign `scope` of `MqttLensWeb.Auth`.
      It calls no function of `MqttLens.Auth.Sessions` and does not read the session map.
    * The assign `scope` never changes. The view scope (`scope`, narrowed with
      `MqttLens.Authz.narrow/2`) is in another assign. Each `set_filter` narrows `scope`
      again, so a new filter replaces the old filter. `""` resets to `scope`.
    * `handle_event/3` first calls `MqttLensWeb.LiveEvents.check(event, params, sub)`
      (`check/3`: `check/2` does not log), with `sub` of `current_user`. An error changes
      nothing in the render. All six events of the allow-list are safe to send: `pause`
      and `resume` do not stop the LiveView.
    * `select_topic` calls `MqttLens.Authz.visible?/2` with the view scope before it calls a
      Store function with the topic. When the result is `false`, it calls no Store function
      with a topic. Thus a topic that only the view filter hides is "not found" too.
    * `handle_params/3` ignores all query parameters. No event changes the URL.

    * Over the socket limit (`limit_reached` assign, ml-dek.6), `mount/3` reads no Store data.
      The tests of this rule are in the limit tests of ml-dek.6.

  ## Contract: limits

    * At most 500 children of one node (and of the root) are in the render and in the
      assigns. The rest shows as "N more": N is the number of the children that are not in
      the render, from visible topics only.
    * At most 50 expanded nodes. The root is not one of them. An `expand_node` above the
      limit changes nothing.
    * The assigns hold only the children of the root and of the expanded nodes, never the
      full list of the topics.

  ## Contract: elements

  In the tree, `<node>` is the `node` value of `MqttLensWeb.TopicTree.children/3`: the raw
  path, not sanitized. The raw path is only in the three attributes `data-tree-node`,
  `phx-value-node` and `phx-value-topic`. There each CR is `"+"` (ml-ljf,
  `topics_live_cr_test.exs`).

  | Selector | Element |
  |---|---|
  | `#topic-tree` | The tree. Always in the render. |
  | `#topic-tree [data-tree-node="<node>"]` | One element for each node in the render. It holds the next four elements. When it also holds the elements of its child nodes, they come after its own. |
  | `[data-tree-level]` | The text is `Display.sanitize(level)`. |
  | `[data-tree-count]` | The text is the count as a decimal integer. |
  | `[phx-click="expand_node"][phx-value-node="<node>"]` | One for each node that has visible children. |
  | `[phx-click="select_topic"][phx-value-topic="<node>"]` | One for each node that is a visible topic, and for no other node. |
  | `#topic-tree [data-tree-more]` | "N more". Only when a node has more than 500 children. The text starts with N and "more". |
  | `#filter-form` | The form with `phx-submit="set_filter"`, one input with the name `filter` and a submit `<button>` with no name. It has no other named field (`LiveEvents` rejects extra keys). |
  | `#filter-error` | The fixed error text of a bad filter. Not in the render when the last filter was valid. |
  | `#topic-not-found` | The fixed text for a selected topic that is hidden or does not exist. It does not show the topic. |
  | `#topic-detail` | The detail. The elements below are in it. |
  | `#detail-topic` | The text is `Display.sanitize(topic)`. Only for a visible topic that exists. |
  | `#detail-payload` | A `<pre>` with the `data` of the `MqttLens.Display` view. Not there for an evicted payload. |
  | `#detail-view-error` | A fixed text, when the selected view cannot show the payload (for example JSON view, payload is not JSON). |
  | `#detail-size` | The text has the original size as a decimal integer in bytes, with no separators. |
  | `#detail-truncated` | In each view, but only when the payload is cut (by the Store or by the 64 KiB display limit). The text has the original size as in `#detail-size`. |
  | `#detail-evicted` | Only when the Store evicted the payload. |
  | `#detail-retain` | The attribute `data-retain` is `"true"` or `"false"`. The text is different for the two values. |
  | `#detail-qos` | The text has the QoS digit. |
  | `#detail-received-at` | A `<time>` with `datetime` = `received_at` in ISO 8601, UTC. The text is absolute ("3 s ago" would change with no event). |
  | `[phx-click="set_view"][phx-value-view="text"]`, also `json` and `hex` | The view buttons in the detail of a visible topic. |

  A binary payload (not valid UTF-8) shows as hex in the text view, because binary payloads
  show as hex only.

  ## Not fixed by these tests

  The spec does not say what a second `expand_node` of an expanded node does, if expanded
  nodes stay expanded after `set_filter`, and what the detail shows when a new view filter
  hides the selected topic. CSS classes and texts are also free.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, change the application env and change the global logger level.
  """
  use MqttLensWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz
  alias MqttLens.Display
  alias MqttLens.Store
  alias MqttLensWeb.LiveEvents
  alias MqttLensWeb.LiveLimits

  @moduletag :capture_log

  @allow ["telemetry/#", "events/#"]
  @deny ["events/dev/secrets/#"]

  @visible %{
    "events/dev" => "visible-parent",
    "events/dev/login" => "visible-login",
    "telemetry/dev/hum" => "visible-hum",
    "telemetry/dev/temp" => "visible-temp",
    "telemetry/prod/temp" => "visible-prod"
  }

  # Topics that exist and that the scope hides: a deny filter, no allow filter, $SYS.
  @hidden ["events/dev/secrets/hidden-k9", "internal-zone/hidden-q7", "$SYS/hidden-s3"]
  @hidden_payload "HIDDEN-PAYLOAD-4711"
  # Not in any filter that the tests send, so an echo of the filter does not match.
  @hidden_markers ["hidden-k9", "hidden-q7", "hidden-s3", @hidden_payload]

  @views ["text", "json", "hex"]

  setup do
    # The tests open more tabs and send more events than MqttLensWeb.LiveLimits (ml-dek.6)
    # permits. Its limits have their own tests.
    original = Application.fetch_env(:mqtt_lens, LiveLimits)

    Application.put_env(:mqtt_lens, LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:mqtt_lens, LiveLimits, value)
        :error -> Application.delete_env(:mqtt_lens, LiveLimits)
      end
    end)

    # Each tab has its own session of the same user, more than the default limit of 5.
    start_test_sessions(max_per_sub: 1_000)
    :ok
  end

  # --- helpers: Store and LiveView --------------------------------------------------

  defp start_filled_store(_ctx \\ %{}) do
    start_test_store()
    for {topic, payload} <- @visible, do: put_message!(topic, payload)
    for topic <- @hidden, do: put_message!(topic, @hidden_payload)
    :ok
  end

  defp conn_for(scope), do: logged_in_conn(create_session!(%{scope: scope}))

  defp open(scope, path \\ "/") do
    {:ok, view, _html} = live(conn_for(scope), path)
    view
  end

  defp default_scope, do: scope(@allow, @deny)

  defp expand(view, node), do: render_click(view, "expand_node", %{"node" => node})
  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_view(view, name), do: render_click(view, "set_view", %{"view" => name})
  defp set_filter(view, filter), do: render_submit(view, "set_filter", %{"filter" => filter})

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # --- helpers: HTML ----------------------------------------------------------------

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp present?(html, selector), do: not Enum.empty?(query(html, selector))

  # The trimmed text of the one element that matches the selector.
  defp text(html, selector) do
    found = query(html, selector)
    assert Enum.count(found) == 1, "expected one #{selector} in: #{html}"
    found |> LazyHTML.text() |> String.trim()
  end

  defp attr(html, selector, name) do
    found = query(html, selector)
    assert Enum.count(found) == 1, "expected one #{selector} in: #{html}"
    found |> LazyHTML.attribute(name) |> List.first()
  end

  # The nodes of the render: node => %{level, count, topic?, expand?}.
  defp tree(html) do
    assert present?(html, "#topic-tree"), "expected #topic-tree in: #{html}"
    rows = for row <- query(html, "#topic-tree [data-tree-node]"), do: tree_row(row)
    nodes = Map.new(rows)
    assert map_size(nodes) == length(rows), "a node is in the render more than one time"
    nodes
  end

  defp tree_row(row) do
    [node] = LazyHTML.attribute(row, "data-tree-node")

    {node,
     %{
       level: first_text(row, "[data-tree-level]"),
       count: row |> first_text("[data-tree-count]") |> String.to_integer(),
       topic?: node in button_values(row, "select_topic", "phx-value-topic"),
       expand?: node in button_values(row, "expand_node", "phx-value-node")
     }}
  end

  # The own elements of a node come before the elements of its children.
  defp first_text(row, selector) do
    assert [first | _] = row |> LazyHTML.query(selector) |> Enum.to_list()
    first |> LazyHTML.text() |> String.trim()
  end

  defp button_values(row, event, attribute) do
    row |> LazyHTML.query("[phx-click='#{event}']") |> LazyHTML.attribute(attribute)
  end

  defp counts(html), do: Map.new(tree(html), fn {node, row} -> {node, row.count} end)

  # Makes the renders of two tabs comparable. Only two things are normalized, because they
  # are different in each tab:
  #   * the CSRF token of the logout form (the hidden input `_csrf_token`): it is masked with
  #     random bytes in each process,
  #   * the wrapper element that `render/1` of the test adds (render_click/3 does not add it):
  #     its random `id` and the signed tokens `data-phx-session` and `data-phx-static`.
  defp normalize(html) do
    csrf = ~r/<input[^>]*name="_csrf_token"[^>]*>/
    assert [_one] = Regex.scan(csrf, html), "expected one CSRF input in: #{html}"
    csrf |> Regex.replace(html, "<csrf-input>") |> drop_wrapper()
  end

  defp drop_wrapper(html) do
    case Regex.run(~r/\A<div id="phx-[^"]*"[^>]*data-phx-session="[^>]*>(.*)<\/div>\z/s, html) do
      [_all, inner] -> inner
      nil -> html
    end
  end

  defp assert_no_hidden(html) do
    for marker <- @hidden_markers, do: refute(html =~ marker, "#{marker} is in: #{html}")

    for {node, _row} <- tree(html) do
      assert Enum.any?(@visible, fn {topic, _} ->
               String.starts_with?(topic <> "/", node <> "/")
             end),
             "the node #{inspect(node)} has no visible topic"
    end
  end

  # --- helpers: trace ---------------------------------------------------------------

  # Traces the calls of `mfas` in an own trace session. The messages go to the test process.
  defp start_trace(process, mfas, match_spec \\ true) do
    session = :trace.session_create(:topics_live_probe, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)

    for {module, _fun, _arity} = mfa <- mfas do
      {:module, ^module} = Code.ensure_loaded(module)
      assert :trace.function(session, mfa, match_spec, [:local]) > 0, "no #{inspect(mfa)}"
    end

    :trace.process(session, process, true, [:call])
    session
  end

  # The trace messages of the process, in order. Removes them from the mailbox.
  defp traced(session, pid) do
    ref = :trace.delivered(session, pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
    drain_trace(pid, [])
  end

  defp drain_trace(pid, acc) do
    receive do
      {:trace, ^pid, :call, mfa} -> drain_trace(pid, [mfa | acc])
      {:trace, ^pid, :call, mfa, caller} -> drain_trace(pid, [{mfa, caller} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @event_mfas [
    {LiveEvents, :check, 3},
    {Authz, :visible?, 2},
    {Authz, :narrow, 2},
    {Store, :_, :_}
  ]

  # The calls that the LiveView makes for one event.
  defp calls(view, fun) do
    session = start_trace(view.pid, @event_mfas)
    fun.()
    calls = traced(session, view.pid)
    :trace.session_destroy(session)
    calls
  end

  # The public Store functions that take a topic.
  defp topic_reads(calls) do
    for {Store, fun, [topic]} <- calls, fun in [:last, :history, :count], do: topic
  end

  # --- criterion 1: mount -------------------------------------------------------------

  describe "mount uses only the scope of MqttLensWeb.Auth (criterion 1)" do
    setup :start_filled_store

    test "the static and the connected render show the same tree" do
      conn = get(conn_for(default_scope()), "/")
      static = html_response(conn, 200)
      {:ok, view, _html} = live(conn)

      assert counts(static) == %{"events" => 2, "telemetry" => 3}
      assert counts(render(view)) == counts(static)
      assert_no_hidden(static)
      assert_no_hidden(render(view))
    end

    test "only MqttLensWeb.Auth calls Auth.Sessions, in both mounts" do
      conn = conn_for(default_scope())
      caller = [{:_, [], [{:message, {:caller}}]}]
      session = start_trace(:new_processes, [{Sessions, :_, :_}], caller)

      # A process cannot trace itself, so the static render runs in a task.
      task = Task.async(fn -> get(conn, "/") end)
      static = Task.await(task)
      {:ok, view, _html} = live(conn, "/")
      assert tree(html_response(static, 200)) == tree(render(view))

      for pid <- [task.pid, view.pid] do
        callers = for {_mfa, {module, _fun, _arity}} <- traced(session, pid), do: module
        # Self-check: on_mount calls Sessions.lookup/1, so the trace is not empty.
        assert MqttLensWeb.Auth in callers
        assert Enum.uniq(callers) -- [MqttLensWeb.Auth, Sessions] == []
      end
    end

    test "other values in the session map have no effect" do
      wide = scope(["#", "$SYS/#"])
      token = create_session!(%{scope: default_scope()})

      extra = %{
        "scope" => wide,
        "current_scope" => wide,
        "view_scope" => wide,
        "topic" => "telemetry/dev/temp",
        "filter" => "events/#"
      }

      conn = Plug.Test.init_test_session(build_conn(), Map.merge(session_for(token), extra))
      {:ok, view, _html} = live(conn, "/")
      html = render(view)

      assert counts(html) == %{"events" => 2, "telemetry" => 3}
      refute present?(html, "#detail-topic")
      assert_no_hidden(html)
    end

    test "the signed-in line and the logout form stay on the page" do
      html = render(open(default_scope()))

      assert html =~ "Signed in as Alice"
      assert present?(html, "form[action='/auth/logout'] button")
    end
  end

  # --- criterion 2: the tree ------------------------------------------------------------

  describe "tree (criterion 2)" do
    setup :start_filled_store

    test "the root shows the first levels with the visible counts only" do
      html = render(open(default_scope()))

      # events has 3 topics and telemetry has 3 topics. One of events is hidden.
      assert %{
               "events" => %{level: "events", count: 2, topic?: false, expand?: true},
               "telemetry" => %{level: "telemetry", count: 3, topic?: false, expand?: true}
             } = tree(html)

      assert map_size(tree(html)) == 2
      assert_no_hidden(html)
    end

    test "the expand button shows the children of the node with the visible counts" do
      view = open(default_scope())

      html =
        view
        |> element("#topic-tree [phx-click='expand_node'][phx-value-node='events']")
        |> render_click()

      assert %{level: "dev", count: 2, topic?: true, expand?: true} = tree(html)["events/dev"]
      refute Map.has_key?(tree(html), "events/dev/login")

      html =
        view
        |> element("#topic-tree [phx-click='expand_node'][phx-value-node='events/dev']")
        |> render_click()

      assert %{level: "login", count: 1, topic?: true} = tree(html)["events/dev/login"]

      assert Enum.sort(Map.keys(tree(html))) ==
               ["events", "events/dev", "events/dev/login", "telemetry"]

      refute html =~ "secrets"
      assert_no_hidden(html)
    end

    test "$SYS shows only with an explicit allow filter" do
      html = render(open(scope(["#"])))
      assert counts(html) == %{"events" => 3, "internal-zone" => 1, "telemetry" => 3}
      refute html =~ "$SYS"

      html = render(open(scope(["#", "$SYS/#"])))
      assert counts(html)["$SYS"] == 1
    end

    test "a view filter changes the nodes and the counts" do
      view = open(default_scope())

      assert counts(set_filter(view, "+/dev/#")) == %{"events" => 2, "telemetry" => 2}
      assert counts(expand(view, "telemetry"))["telemetry/dev"] == 2
      refute Map.has_key?(tree(render(view)), "telemetry/prod")
    end

    test "a view filter also applies to nodes that are expanded already" do
      view = open(default_scope())
      assert Map.has_key?(tree(expand(view, "telemetry")), "telemetry/dev")

      html = set_filter(view, "telemetry/prod/#")

      assert counts(html)["telemetry"] == 1
      refute Map.has_key?(tree(html), "telemetry/dev")
      refute Map.has_key?(tree(html), "events")
    end

    test "a scope with no role shows an empty tree" do
      html = render(open(%MqttLens.Authz.Scope{}))

      assert tree(html) == %{}
      assert_no_hidden(html)
    end
  end

  describe "tree limits" do
    test "a node with more than 500 children shows 500 of them and the number of the rest" do
      start_test_store()
      for n <- 1..505, do: put_message!("big/c#{n}", "x")
      denied = for n <- 1..7, do: "big/zz-denied-#{n}"
      for topic <- denied, do: put_message!(topic, "x")

      view = open(scope(["big/#"], denied))
      refute present?(render(view), "#topic-tree [data-tree-more]")

      html = expand(view, "big")
      children = Map.delete(tree(html), "big")

      assert tree(html)["big"].count == 505
      assert map_size(children) == 500
      assert text(html, "#topic-tree [data-tree-more]") =~ ~r/^5\s+more\b/
      refute html =~ "zz-denied"
    end

    test "a node with 500 children shows all of them" do
      start_test_store()
      for n <- 1..500, do: put_message!("big/c#{n}", "x")

      html = ["#"] |> scope() |> open() |> expand("big")

      assert map_size(tree(html)) == 501
      refute present?(html, "#topic-tree [data-tree-more]")
    end

    test "the root has the same limit of 500 children" do
      start_test_store()
      for n <- 1..503, do: put_message!("root#{n}", "x")

      html = render(open(scope(["#"])))

      assert map_size(tree(html)) == 500
      assert text(html, "#topic-tree [data-tree-more]") =~ ~r/^3\s+more\b/
    end

    test "an expand_node above 50 expanded nodes is ignored" do
      start_test_store()
      for n <- 1..51, do: put_message!("n#{n}/leaf", "x")
      view = open(scope(["#"]))

      for n <- 1..50, do: expand(view, "n#{n}")
      before = render(view)

      for n <- 1..50, do: assert(Map.has_key?(tree(before), "n#{n}/leaf"))
      assert normalize(expand(view, "n51")) == normalize(before)
      refute Map.has_key?(tree(before), "n51/leaf")
    end

    test "the assigns do not hold topics below a node that is not expanded" do
      start_test_store()
      for n <- 1..20, do: put_message!("closed/leaf-#{n}", "x")
      view = open(scope(["#"]))

      assert counts(render(view)) == %{"closed" => 20}
      refute inspect(assigns(view), limit: :infinity, printable_limit: :infinity) =~ "leaf-7"
    end
  end

  # --- criterion 3: events ---------------------------------------------------------------

  describe "events (criterion 3)" do
    setup :start_filled_store

    for {event, params} <- [
          {"select_topic", %{"topic" => "telemetry/dev/temp"}},
          {"expand_node", %{"node" => "telemetry"}},
          {"set_filter", %{"filter" => "telemetry/#"}},
          {"set_view", %{"view" => "hex"}},
          {"pause", %{}},
          {"resume", %{}}
        ] do
      @event event
      @params params
      test "#{event} goes through LiveEvents.check/3 with the sub, before Authz and Store" do
        view = open(default_scope())
        calls = calls(view, fn -> render_hook(view, @event, @params) end)

        assert [{LiveEvents, :check, [@event, @params, "user-1"]} | rest] = calls
        refute Enum.any?(rest, &match?({LiveEvents, :check, _}, &1))
        assert Process.alive?(view.pid)
      end
    end

    for {name, event, params} <- [
          {"an unknown event", "delete_topic", %{"topic" => "telemetry/dev/temp"}},
          {"an extra key", "select_topic", %{"topic" => "telemetry/dev/temp", "x" => "1"}},
          {"a missing key", "set_filter", %{}},
          {"a value that is not a string", "expand_node", %{"node" => ["telemetry"]}},
          {"a value above 1 024 bytes", "select_topic",
           %{"topic" => String.duplicate("a", 1_025)}},
          {"an unknown view", "set_view", %{"view" => "html"}}
        ] do
      @event event
      @params params
      test "#{name} changes nothing, reads nothing and logs authz_denied" do
        level = Logger.level()
        Logger.configure(level: :info)
        on_exit(fn -> Logger.configure(level: level) end)

        view = open(default_scope())
        before = render(view)

        {calls, log} =
          with_log(fn -> calls(view, fn -> render_hook(view, @event, @params) end) end)

        assert [{LiveEvents, :check, [@event, @params, "user-1"]}] = calls
        assert log =~ "authz_denied"
        assert log =~ "user-1"
        assert normalize(render(view)) == normalize(before)
      end
    end

    test "select_topic checks the topic before it reads the Store" do
      view = open(default_scope())
      topic = "telemetry/dev/temp"
      calls = calls(view, fn -> select(view, topic) end)

      check = Enum.find_index(calls, &match?({Authz, :visible?, [_scope, ^topic]}, &1))
      read = Enum.find_index(calls, &match?({Store, _fun, [^topic]}, &1))

      assert is_integer(check), "no call of Authz.visible?/2 with the topic"
      assert is_integer(read), "no read of the topic (self-check of the trace)"
      assert check < read
      assert Enum.uniq(topic_reads(calls)) == [topic]
    end

    test "select_topic of a hidden topic reads no topic of the Store" do
      view = open(default_scope())

      for topic <- @hidden do
        calls = calls(view, fn -> select(view, topic) end)

        assert Enum.any?(calls, &match?({Authz, :visible?, [_scope, ^topic]}, &1))
        assert topic_reads(calls) == []
      end
    end

    test "set_filter narrows the scope of the session with Authz.narrow/2" do
      view = open(default_scope())
      session_scope = assigns(view).scope
      set_filter(view, "events/#")

      calls = calls(view, fn -> set_filter(view, "telemetry/#") end)

      assert [[^session_scope, "telemetry/#"]] =
               for({Authz, :narrow, args} <- calls, do: args)
    end
  end

  # --- criteria 4 and 5: hidden is the same as not there ------------------------------------

  describe "a hidden topic is the same as no topic (criterion 4)" do
    setup :start_filled_store

    # Not one of these topics exists for the user.
    @not_there [
      "events/dev/secrets/not-there",
      "internal-zone/not-there",
      "$SYS/not-there",
      "telemetry/dev/not-there",
      "telemetry/dev",
      "telemetry/#",
      ""
    ]

    test "select_topic gives the same render, in a new tab" do
      missing = default_scope() |> open() |> select("no/such/topic") |> normalize()
      assert present?(missing, "#topic-not-found")
      refute present?(missing, "#detail-topic")

      for topic <- @hidden ++ @not_there do
        html = default_scope() |> open() |> select(topic)
        assert_no_hidden(html)
        assert normalize(html) == missing, "the render of #{topic} is different"
      end

      # Self-check: the compare sees a difference for a visible topic.
      visible = default_scope() |> open() |> select("telemetry/dev/temp") |> normalize()
      assert visible != missing
    end

    test "select_topic gives the same render after a visible topic, in each view" do
      for name <- @views do
        render_after = fn topic ->
          view = open(default_scope())
          expand(view, "events")
          select(view, "telemetry/dev/temp")
          set_view(view, name)
          view |> select(topic) |> normalize()
        end

        missing = render_after.("no/such/topic")
        assert present?(missing, "#topic-not-found")
        refute missing =~ "visible-temp"

        for topic <- @hidden, do: assert(render_after.(topic) == missing)
      end
    end

    test "set_view after a hidden topic gives the same render and no data" do
      for name <- @views do
        render_after = fn topic ->
          view = open(default_scope())
          select(view, topic)
          view |> set_view(name) |> normalize()
        end

        missing = render_after.("no/such/topic")

        for topic <- @hidden do
          html = render_after.(topic)
          assert_no_hidden(html)
          assert html == missing
        end
      end
    end

    test "a topic that only the view filter hides is the same as no topic" do
      render_after = fn topic ->
        view = open(default_scope())
        set_filter(view, "events/#")
        view |> select(topic) |> normalize()
      end

      missing = render_after.("no/such/topic")
      assert present?(missing, "#topic-not-found")
      assert render_after.("telemetry/dev/temp") == missing
    end
  end

  describe "a hidden node is the same as no node (criterion 5)" do
    setup :start_filled_store

    @hidden_nodes ["events/dev/secrets", "internal-zone", "$SYS"]

    test "expand_node gives the same render" do
      missing = default_scope() |> open() |> expand("no/such/node") |> normalize()

      for node <- @hidden_nodes do
        html = default_scope() |> open() |> expand(node)
        assert_no_hidden(html)
        refute html =~ node
        assert normalize(html) == missing, "the render of #{node} is different"
      end
    end

    test "expand_node gives the same render below an expanded parent and after a new filter" do
      render_after = fn node ->
        view = open(default_scope())
        expand(view, "events")
        expand(view, "events/dev")
        first = view |> expand(node) |> normalize()
        {first, view |> set_filter("events/#") |> normalize()}
      end

      missing = render_after.("events/dev/not-there")
      for node <- @hidden_nodes, do: assert(render_after.(node) == missing)
    end
  end

  # --- criterion 6: the view filter ------------------------------------------------------------

  describe "set_filter (criterion 6)" do
    setup :start_filled_store

    test "the filter form narrows the tree" do
      view = open(default_scope())

      html = view |> form("#filter-form", %{"filter" => "events/#"}) |> render_submit()

      assert counts(html) == %{"events" => 2}
      assert query(html, "#filter-form [name]") |> LazyHTML.attribute("name") == ["filter"]
      assert present?(html, "#filter-form button:not([name])")
    end

    test "no filter shows a topic that the session scope hides" do
      for filter <- [
            "#",
            "$SYS/#",
            "+/#",
            "+/+",
            "internal-zone/#",
            "events/dev/secrets/#",
            "events/dev/secrets/+"
          ] do
        view = open(default_scope())
        assert_no_hidden(set_filter(view, filter))

        for node <- ["events", "events/dev" | @hidden_nodes],
            do: assert_no_hidden(expand(view, node))

        for topic <- @hidden do
          html = select(view, topic)
          assert_no_hidden(html)
          refute present?(html, "#detail-topic")
        end
      end
    end

    test "\"#\" gives the same tree as no filter" do
      view = open(default_scope())
      before = tree(render(view))

      assert tree(set_filter(view, "#")) == before
    end

    test "a filter that matches only hidden topics gives an empty tree" do
      view = open(default_scope())

      for filter <- ["$SYS/#", "internal-zone/#", "events/dev/secrets/#"],
          do: assert(tree(set_filter(view, filter)) == %{})
    end

    test "a new filter replaces the old filter, and an empty filter resets to the scope" do
      view = open(default_scope())
      before = counts(render(view))

      assert counts(set_filter(view, "events/#")) == %{"events" => 2}
      assert counts(set_filter(view, "telemetry/#")) == %{"telemetry" => 3}
      assert counts(set_filter(view, "")) == before
    end

    test "the scope assign never changes" do
      view = open(default_scope())
      scope = assigns(view).scope

      for filter <- ["events/#", "#", "$SYS/#", "bad/#/filter", ""] do
        set_filter(view, filter)
        assert assigns(view).scope == scope, "the scope changed after #{inspect(filter)}"
      end
    end

    test "a bad filter shows a fixed error text and keeps the view scope" do
      view = open(default_scope())
      html = set_filter(view, "telemetry/#")
      refute present?(html, "#filter-error")
      before = tree(html)

      errors =
        for filter <- ["events/#/bad-one", "events/x+", "bad#two"] do
          html = set_filter(view, filter)
          assert tree(html) == before
          text(html, "#filter-error")
        end

      assert [error] = Enum.uniq(errors)
      assert error != ""

      html = set_filter(view, "events/#")
      refute present?(html, "#filter-error")
      assert counts(html) == %{"events" => 2}
    end
  end

  # --- criterion 7: the detail -------------------------------------------------------------------

  describe "topic detail (criterion 7)" do
    defp open_detail(topic) do
      view = open(scope(["#"]))
      select(view, topic)
      view
    end

    defp assert_size(html, size) do
      assert text(html, "#detail-size") =~ ~r/(?<!\d)#{size}(?!\d)/
    end

    defp payload_text(html), do: text(html, "#topic-detail pre#detail-payload")

    test "the select button shows the last message of the topic" do
      start_test_store()
      put_message!("t/a", "first-message")
      entry = put_message!("t/a", "last-message")
      view = open(scope(["#"]))
      expand(view, "t")

      html =
        view
        |> element("#topic-tree [phx-click='select_topic'][phx-value-topic='t/a']")
        |> render_click()

      assert text(html, "#topic-detail #detail-topic") == "t/a"
      assert payload_text(html) == "last-message"
      refute html =~ "first-message"
      assert_size(html, entry.size)
      refute present?(html, "#detail-truncated")
      refute present?(html, "#detail-evicted")
      refute present?(html, "#detail-view-error")
      refute present?(html, "#topic-not-found")
    end

    test "the received time is the time of the entry" do
      start_test_store()
      entry = put_message!("t/a", "x")
      html = render(open_detail("t/a"))

      assert {:ok, time, 0} =
               html
               |> attr("#topic-detail time#detail-received-at", "datetime")
               |> DateTime.from_iso8601()

      assert DateTime.to_unix(time) == div(entry.received_at, 1_000)
      assert text(html, "#detail-received-at") != ""
    end

    test "retain and qos are the values of the entry" do
      start_test_store()
      put_message!("t/a", "x", retain: true, qos: 1)
      put_message!("t/b", "x", retain: false, qos: 2)
      a = render(open_detail("t/a"))
      b = render(open_detail("t/b"))

      assert attr(a, "#detail-retain", "data-retain") == "true"
      assert attr(b, "#detail-retain", "data-retain") == "false"
      assert text(a, "#detail-retain") != text(b, "#detail-retain")
      assert text(a, "#detail-qos") =~ ~r/(?<!\d)1(?!\d)/
      assert text(b, "#detail-qos") =~ ~r/(?<!\d)2(?!\d)/
    end

    test "the view buttons show the text, JSON and hex view of Display" do
      start_test_store()
      payload = ~s({"b":[1,2],"a":"<i>x</i>\u202E"})
      put_message!("t/a", payload)
      view = open_detail("t/a")

      for {name, {:ok, shown}} <- [
            {"hex", Display.hex(payload)},
            {"json", Display.json(payload)},
            {"text", Display.text(payload)}
          ] do
        html =
          view
          |> element("#topic-detail [phx-click='set_view'][phx-value-view='#{name}']")
          |> render_click()

        assert payload_text(html) == String.trim(shown.data), "view #{name}"
        assert_size(html, byte_size(payload))
      end
    end

    test "markup in a payload is escaped in each view" do
      start_test_store()
      payload = ~s|{"k":"<script>alert(1)</script><img src=x onerror=alert(2)>"}|
      put_message!("t/a", payload)
      view = open_detail("t/a")

      for name <- @views do
        html = set_view(view, name)
        refute html =~ "<script"
        refute html =~ "<img src=x"
        refute present?(html, "#detail-payload *")
      end

      assert set_view(view, "text") =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    end

    test "a payload that is not JSON gives an error in the JSON view only" do
      start_test_store()
      put_message!("t/a", "not-json-payload")
      view = open_detail("t/a")

      html = set_view(view, "json")
      assert text(html, "#topic-detail #detail-view-error") != ""
      refute text(html, "#detail-view-error") =~ "not-json-payload"
      assert text(html, "#detail-topic") == "t/a"

      html = set_view(view, "text")
      refute present?(html, "#detail-view-error")
      assert payload_text(html) == "not-json-payload"
    end

    test "a binary payload shows as hex, also in the text view" do
      start_test_store()
      payload = <<0xFF, 0x00, 0xDE, 0xAD, "ascii-part">>
      put_message!("t/a", payload)
      {:ok, shown} = Display.hex(payload)
      view = open_detail("t/a")

      for name <- ["text", "hex"], do: assert(payload_text(set_view(view, name)) == shown.data)
      refute set_view(view, "json") =~ "ascii-part"
    end

    test "an empty payload is not an evicted payload" do
      start_test_store()
      put_message!("t/a", "")
      html = "t/a" |> open_detail() |> set_view("text")

      assert text(html, "#detail-topic") == "t/a"
      assert_size(html, 0)
      refute present?(html, "#detail-evicted")
    end

    test "a payload that the Store cut shows the flag and the original size" do
      start_test_store(small_store_opts())
      entry = put_message!("t/a", String.duplicate("a", 2_345))
      assert entry.truncated and byte_size(entry.payload) == 1_000
      view = open_detail("t/a")

      for name <- @views do
        html = set_view(view, name)

        assert text(html, "#topic-detail #detail-truncated") =~ ~r/(?<!\d)2345(?!\d)/,
               "view #{name}"

        assert_size(html, 2_345)
      end

      assert view |> set_view("text") |> payload_text() == entry.payload
    end

    test "a payload above the 64 KiB display limit shows the flag and the original size" do
      start_test_store()
      entry = put_message!("t/a", String.duplicate("a", 70_001))
      refute entry.truncated
      html = "t/a" |> open_detail() |> set_view("text")

      assert payload_text(html) == String.duplicate("a", 65_536)
      assert text(html, "#topic-detail #detail-truncated") =~ ~r/(?<!\d)70001(?!\d)/
      assert_size(html, 70_001)
    end

    test "an evicted payload shows the evicted state in each view" do
      start_test_store(small_store_opts())
      put_message!("t/a", "evicted-payload", qos: 1)
      entry = fill_until_evicted!("t/a", "fill")
      view = open_detail("t/a")

      for name <- @views do
        html = set_view(view, name)
        assert text(html, "#topic-detail #detail-evicted") != "", "view #{name}"
        refute present?(html, "#detail-payload")
        refute html =~ "evicted-payload"
        assert text(html, "#detail-topic") == "t/a"
        assert_size(html, entry.size)
      end
    end

    test "the page has no style attribute and no hook (criterion 10)" do
      start_filled_store()
      view = open(default_scope())
      expand(view, "telemetry")
      html = select(view, "telemetry/dev/temp")

      assert present?(html, "#detail-topic")
      refute present?(html, "[style], [phx-hook], script, style")
    end
  end

  # --- criterion 8: topic names --------------------------------------------------------------------

  describe "topic names are sanitized (criterion 8)" do
    @hostile_level "\u202Eevil\u0007<x-evil>"
    @hostile_topic "t/#{@hostile_level}/x\ty"
    # The attributes that carry the raw path back to the server. They are not shown.
    @raw_attributes ["data-tree-node", "phx-value-node", "phx-value-topic"]

    defp raw_control?(string), do: string =~ ~r/[\x{202E}\x{0007}\x{0009}]/u

    # The names of the attributes that have a raw control character in the value.
    defp raw_attributes(html, selector) do
      for {name, value} <- html |> query(selector) |> LazyHTML.attributes() |> List.flatten(),
          raw_control?(value),
          uniq: true,
          do: name
    end

    test "the tree and the detail show bidi and control characters as visible escapes" do
      start_test_store()
      put_message!(@hostile_topic, "x")
      view = open(scope(["#"]))
      expand(view, "t")
      expand(view, "t/" <> @hostile_level)
      html = select(view, @hostile_topic)

      assert tree(html)["t/" <> @hostile_level].level == "⟨U+202E⟩evil⟨U+0007⟩<x-evil>"
      assert tree(html)[@hostile_topic].level == "x⟨U+0009⟩y"
      assert tree(html)[@hostile_topic].topic?
      assert text(html, "#detail-topic") == "t/⟨U+202E⟩evil⟨U+0007⟩<x-evil>/x⟨U+0009⟩y"
      assert text(html, "#detail-topic") == Display.sanitize(@hostile_topic)

      for selector <- ["#topic-tree", "#topic-detail"] do
        refute html |> query(selector) |> LazyHTML.text() =~ ~r/[\x{202E}\x{0007}]/u
        assert raw_attributes(html, "#{selector}, #{selector} *") -- @raw_attributes == []
      end

      refute present?(html, "x-evil")
    end
  end

  # --- criterion 9: the URL ---------------------------------------------------------------------------

  describe "query parameters (criterion 9)" do
    setup :start_filled_store

    @query URI.encode_query(%{
             "topic" => "telemetry/dev/temp",
             "node" => "events",
             "filter" => "events/#",
             "view" => "hex"
           })

    test "handle_params ignores all query parameters" do
      plain = default_scope() |> open("/") |> render()
      with_query = default_scope() |> open("/?" <> @query) |> render()
      only_topic = default_scope() |> open("/?topic=telemetry/dev/temp") |> render()

      assert tree(plain) != %{}
      refute present?(only_topic, "#detail-topic")
      assert normalize(with_query) == normalize(plain)
      assert normalize(only_topic) == normalize(plain)
    end

    test "the static render ignores all query parameters" do
      html = default_scope() |> conn_for() |> get("/?" <> @query) |> html_response(200)

      assert counts(html) == %{"events" => 2, "telemetry" => 3}
      refute present?(html, "#detail-topic")
      refute html =~ "visible-temp"
    end

    test "no event puts a topic in the URL" do
      view = open(default_scope())
      expand(view, "telemetry")
      set_filter(view, "telemetry/#")
      html = select(view, "telemetry/dev/temp")

      assert present?(html, "#detail-topic")
      refute_patched(view)
      refute_redirected(view)
      refute present?(html, "#topic-tree [href], #topic-detail [href]")
    end
  end
end
