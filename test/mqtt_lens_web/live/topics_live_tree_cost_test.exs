defmodule MqttLensWeb.TopicsLiveTreeCostTest do
  @moduledoc """
  The cost of the topic tree of `MqttLensWeb.TopicsLive` (ml-y05.35.2.2): the pages share the
  tree, and a page builds no tree when nothing changed.

  Specs: architecture/resource-safety.md ("Process limits"), features/authorization.md
  ("Where the check runs"), architecture/supervision-tree.md ("Crash reports (T17)").

  ## Contract: `MqttLensWeb.TopicTreeCache` (lib/mqtt_lens_web/live/topic_tree_cache.ex)

    * A `GenServer` with the registered name `MqttLensWeb.TopicTreeCache`. It is a child of
      `MqttLens.Supervisor` and starts before `MqttLensWeb.Endpoint`.
    * `fetch(scope, expanded, max_age_ms \\\\ 0)` returns the tree that `TopicsLive` has in the
      assign `tree`: `%{nodes: nodes, more: more}`. The form does not change: a node is a child
      of `TopicTree.children/3` with the keys `:expandable?` and `:branch`, at most 500 nodes
      for each level. `expanded` is the `MapSet` of the open nodes.
    * **Access.** The result is the same as a direct build with `Authz.visible?/2` and the
      given `scope`. The key of a shared result has the full access and the open nodes. The
      access that counts is the one that `Authz.visible?/2` uses (`Scope.checked`). The fields
      `allow`, `deny` and `view` are only a description of it, so a key with only these fields
      is wrong. The key is the full term, not a short hash.
    * **Age.** The result has at least all topics that were in the Store `max_age_ms` before
      the call. With 0, these are all topics that were in the Store at the call. A result of an
      older list is still good when no topic was added since.
    * **Store restart.** A new Store never gives a result of the Store before it, for each
      `max_age_ms` and also when the two have the same number of topics. With no Store the tree
      is empty.
    * **Build.** A build runs in the cache, not in the caller. It calls `Store.topics/0` one
      time. No other function gives the full list of the names. Calls for the same view that
      wait at the same time share one build, also when topics are added while they wait.
    * **Memory.** The number or the size of the kept results has a limit, for each number of
      different views: less than 64 MiB for 300 views with 500 names of 1 000 bytes.
    * **Crash reports.** `format_status/1` shows no topic name and no filter.
    * **Unknown messages.** An unknown call stops the cache with the reason `:unexpected_call`,
      and the supervisor starts it again. An unknown cast or message changes nothing. The log
      has no value of the message.

  ## Contract: `TopicsLive`

    * The static render and the connected page get the tree only from the cache.
    * The static render accepts a result with an age of at most `tree_interval_ms`. The
      connected mount and the events use the age 0.
    * The assign `tree_timer` is the timer of the next `:tree_tick`, or `nil`. The timer is
      never longer than `tree_interval_ms`. After that tick the tree has the new topic. No
      second tick is necessary.
    * All pages with the same view need at most one build for their ticks in one interval, also
      when topics are added all the time. One way: the intervals of all pages start at the same
      times (a multiple of `tree_interval_ms`), and a tick accepts a result that was built after
      the start of its interval.

  ## How the tests count

  A trace of all processes counts the calls of `Store.topics/0` (reads) and the access checks
  of one topic, the marker (checks). A build checks the marker one time for each open level, so
  the checks also count the builds that share only the list of the names. No test needs a fast
  computer.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, change the application env and trace all processes.
  """
  use MqttLensWeb.ConnCase, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog
  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Authz.ScopeGenerators
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive
  alias MqttLensWeb.TopicTreeCache

  @moduletag :capture_log

  @dispatcher_topic "mqtt_lens:messages"
  # In the Store of each test that counts. Never in a batch, so only a build checks it.
  @marker "site/marker"
  @max_children 500
  @mebibyte 1024 * 1024
  @short_interval 50
  # Longer than each test, so the interval does not end in the test.
  @long_interval 60_000
  @timeout 30_000

  setup do
    put_test_env(LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    set_interval(@short_interval)
    # The test client is linked to the test, and it stops with its LiveView.
    Process.flag(:trap_exit, true)
    start_test_sessions()
    start_test_store()
    :ok
  end

  # --- criterion 1 ---------------------------------------------------------------------

  describe "a page with no change (criterion 1)" do
    setup :put_marker

    test "ticks after messages of known topics and after a resync build nothing" do
      store!("site/a")
      view = open()
      render_click(view, "expand_node", %{"node" => "site"})

      cost =
        cost(fn ->
          for _ <- 1..5 do
            batch(view, [store!("site/a")])
            wait_for_tick(view)
            broadcast({:mqtt_lens, :resync})
            wait_for_tick(view)
          end
        end)

      assert_builds(cost, 0)
      assert tree(view) == reference(scope(["#"]), ["site"])
    end

    test "the same filter again builds nothing" do
      view = open()
      set_filter(view, "site/#")
      assert_builds(cost(fn -> set_filter(view, "site/#") end), 0)
    end

    test "a new topic, a new filter and an open node give a new tree with one read each" do
      store!("lab/a")
      view = open()
      session_scope = scope(["#"])

      cost =
        cost(fn ->
          batch(view, [store!("site/new")])
          wait_for_tick(view)
        end)

      assert length(cost.reads) == 1
      assert tree(view) == reference(session_scope, [])

      cost = cost(fn -> render_click(view, "expand_node", %{"node" => "site"}) end)
      assert length(cost.reads) <= 1
      assert tree(view) == reference(session_scope, ["site"])
      assert Enum.any?(tree(view).nodes, &(&1.branch != nil))

      cost = cost(fn -> set_filter(view, "lab/#") end)
      assert length(cost.reads) <= 1
      assert tree(view) == reference(narrow!(session_scope, "lab/#"), ["site"])
      assert node_names(view) == ["lab"]
    end

    test "a new Store with the same number of topics gives its own tree" do
      set_interval(@long_interval)
      scope = scope(["#"])
      conn = conn_for(scope, "user-1")
      view = open(scope)
      static = html_response(get(conn, "/"), 200)
      assert static =~ ~s(data-tree-node="site")

      :ok = stop_supervised(Store)
      assert TopicTreeCache.fetch(scope, MapSet.new(), @long_interval) == %{nodes: [], more: 0}

      start_test_store()
      store!("other/topic")
      assert Store.topics() == ["other/topic"]

      set_filter(view, "")
      assert node_names(view) == ["other"]
      static = html_response(get(conn, "/"), 200)
      assert static =~ ~s(data-tree-node="other")
      refute static =~ ~s(data-tree-node="site")
    end
  end

  # --- criterion 2 ---------------------------------------------------------------------

  describe "ten tabs with the same access and the same view (criterion 2)" do
    setup :put_marker

    test "they open with one build, and one new topic costs one more build" do
      {views, cost} = with_cost(fn -> for n <- 1..10, do: open(scope(["#"]), "user-#{n}") end)
      assert_builds(cost, 1)

      cost =
        cost(fn ->
          batch(hd(views), [store!("lab/new")])
          Enum.each(views, &wait_for_tick/1)
        end)

      assert length(cost.reads) == 1
      assert_builds(cost, 1)
      for view <- views, do: assert(node_names(view) == ["lab", "site"])
    end

    test "with new topics all the time they cost about one build for each interval" do
      set_interval(100)
      views = for n <- 1..10, do: open(scope(["#"]), "user-#{n}")
      start = System.monotonic_time(:millisecond)

      cost =
        cost(fn ->
          for n <- 1..200 do
            broadcast({:mqtt_lens, :batch, [store!("lab/n#{n}")]})
            Process.sleep(5)
          end

          Enum.each(views, &wait_for_tick/1)
        end)

      intervals = div(System.monotonic_time(:millisecond) - start, 100) + 1
      # Two times the limit of the contract. Ten tabs that do not share need about 10.
      assert_builds(cost, 2 * intervals + 2)
      expected = reference(scope(["#"]), [])
      for view <- views, do: assert(tree(view) == expected)
    end

    test "ten calls that wait at the same time share one build, also while topics are added" do
      scope = scope(["#"])
      cache = Process.whereis(TopicTreeCache)
      :ok = :sys.suspend(cache)

      calls =
        for _ <- 1..10, do: Task.async(fn -> TopicTreeCache.fetch(scope, MapSet.new(), 0) end)

      wait_until(fn -> queue_len(cache) >= 10 end)

      cost =
        cost(fn ->
          writer = Task.async(fn -> store_until_stop(1) end)
          wait_until(fn -> Store.stats().topics > 1 end)
          :ok = :sys.resume(cache)
          trees = Task.await_many(calls, @timeout)
          send(writer.pid, :stop)
          Task.await(writer, @timeout)
          assert [_one] = Enum.uniq(trees)
        end)

      assert length(cost.reads) == 1
    end
  end

  # --- criterion 3 ---------------------------------------------------------------------

  describe "a shared result has the access of the page (criterion 3)" do
    property "it is the same as a direct build with Authz.visible?/2, for random roles" do
      check all(
              topics <- list_of(ScopeGenerators.topic(), min_length: 1, max_length: 10),
              users <- list_of(user(), min_length: 2, max_length: 4),
              open_nodes <- list_of(member_of(all_prefixes(topics)), max_length: 4),
              max_age <- member_of([0, @long_interval]),
              max_runs: 100
            ) do
        _ = stop_supervised(Store)
        start_test_store()
        for topic <- Enum.uniq(topics), do: store!(topic)

        views =
          for {role_maps, groups, filters} <- users,
              scope <- [compile(role_maps, groups), compile(role_maps, groups, filters)],
              expanded <- [[], open_nodes],
              do: {scope, expanded}

        # The second time in the opposite order, so each view also gets a kept result.
        for {scope, expanded} <- views ++ Enum.reverse(views) do
          assert TopicTreeCache.fetch(scope, MapSet.new(expanded), max_age) ==
                   reference(scope, expanded)
        end
      end
    end

    test "scopes that are almost the same do not get the result of each other" do
      for topic <- ["a/1", "a/2", "b/1", "b/2", "a,b", "a/b/c", "$SYS/up"], do: store!(topic)
      all = scope(["#"])
      narrow = scope(["a/1"], ["b/#"])

      scopes = [
        all,
        scope(["#", "$SYS/#"]),
        scope(["#"], ["a/#"]),
        scope(["#"], ["a/1"]),
        scope(["#", "a/#"]),
        scope(["a/#"]),
        scope(["a/#", "b/#"]),
        scope(["a/#"], ["b/#"]),
        scope(["a,b"]),
        scope(["a", "b"]),
        narrow!(all, "a/#"),
        narrow!(all, "+/1"),
        all |> narrow!("a/#") |> narrow!("+/1"),
        narrow!(scope(["#"], ["a/1"]), "a/#"),
        narrow,
        # The fields say more than the scope permits. Authz.visible?/2 does not read them.
        %{narrow | allow: all.allow, deny: all.deny, view: all.view, roles: all.roles},
        %{all | checked: nil},
        %Authz.Scope{}
      ]

      views = for scope <- scopes, expanded <- [[], ["a"], ["a", "a/b"]], do: {scope, expanded}

      for {scope, expanded} <- views ++ Enum.reverse(views) do
        assert TopicTreeCache.fetch(scope, MapSet.new(expanded), @long_interval) ==
                 reference(scope, expanded),
               "wrong tree for #{inspect(Map.from_struct(scope))}, open nodes #{inspect(expanded)}"
      end
    end

    test "pages of two users and of two filters show only their own topics" do
      set_interval(@long_interval)
      for topic <- ["site/a", "site/hidden-k9", "hidden-zone/b"], do: store!(topic)
      wide = scope(["#"])
      small = scope(["#"], ["site/hidden-k9", "hidden-zone/#"])

      for _ <- 1..2 do
        assert static_page(wide) =~ "hidden-zone"
        refute static_page(small) =~ "hidden-"

        wide_view = open(wide, "user-wide")
        small_view = open(small, "user-small")
        filtered = open(wide, "user-wide")
        set_filter(filtered, "site/a")

        for view <- [wide_view, small_view, filtered],
            do: render_click(view, "expand_node", %{"node" => "site"})

        assert render(wide_view) =~ "hidden-k9"
        refute render(small_view) =~ "hidden-"
        refute render(filtered) =~ "hidden-"
        assert tree(wide_view) == reference(wide, ["site"])
        assert tree(small_view) == reference(small, ["site"])
        assert tree(filtered) == reference(narrow!(wide, "site/a"), ["site"])
      end
    end

    test "a page shows the tree of the reference (self-check of the test)" do
      for topic <- ["a", "a/b", "a/b/c", "a-b", "/x", "d//e"], do: store!(topic)
      view = open()
      for node <- ["a", "a/b", "d"], do: render_click(view, "expand_node", %{"node" => node})
      assert tree(view) == reference(scope(["#"]), ["a", "a/b", "d"])
    end
  end

  # --- criterion 4 ---------------------------------------------------------------------

  describe "the static page (criterion 4)" do
    setup :put_marker

    test "many requests share one build" do
      cost = cost(fn -> for _ <- 1..20, do: static_page(scope(["#"])) end)
      assert_builds(cost, 1)
    end

    test "many requests in one interval share the build, also when topics are added" do
      set_interval(@long_interval)

      cost =
        cost(fn ->
          for n <- 1..20 do
            store!("lab/n#{n}")
            assert static_page(scope(["#"])) =~ ~s(data-tree-node="site")
          end
        end)

      # Two, because an interval can end in the test.
      assert_builds(cost, 2)
    end
  end

  # --- criterion 5 ---------------------------------------------------------------------

  describe "a new topic (criterion 5)" do
    test "is in the tree after the first tick, and the tick is at most one interval away" do
      view = open()
      # A different time in the interval in each round. The last build is always new.
      for n <- 1..15 do
        topic = "new-#{n}"
        Process.sleep(rem(n * 7, @short_interval))
        broadcast({:mqtt_lens, :batch, [store!(topic)]})

        timer = assigns(view).tree_timer

        if timer do
          assert (Process.read_timer(timer) || 0) <= @short_interval
          wait_until(fn -> assigns(view).tree_timer != timer end)
        end

        assert topic in node_names(view), "#{topic} is not in the tree after the tick"
      end
    end

    test "is in the tree of each page that opens and after each event, with no tick" do
      set_interval(@long_interval)
      store!("first")
      scope = scope(["#"])
      assert static_page(scope) =~ ~s(data-tree-node="first")
      view = open(scope)

      store!("second")
      assert node_names(open(scope, "user-2")) == ["first", "second"]

      store!("third/a")
      set_filter(view, "")
      assert node_names(view) == ["first", "second", "third"]

      store!("fourth")
      render_click(view, "expand_node", %{"node" => "third"})
      assert tree(view) == reference(scope, ["third"])
    end

    test "is in each result with the age 0, also immediately after a build" do
      scope = scope(["#"])

      for n <- 1..300 do
        store!("n/#{n}")
        assert %{nodes: [%{node: "n", count: ^n}]} = TopicTreeCache.fetch(scope, MapSet.new())
      end
    end
  end

  # --- criterion 7 ---------------------------------------------------------------------

  describe "50 000 topics with names of 1 000 bytes (criterion 7)" do
    test "a page opens, runs events and does not hold the list of the names" do
      for n <- 1..25_000 do
        store!(long_name("building-#{rem(n, 40)}/floor-#{rem(n, 9)}/device-#{n}/"))
        store!(long_name("flat-#{n}-"))
      end

      assert %{topics: 50_000} = Store.stats()
      test_pid = self()

      {view, cost} =
        with_cost(fn ->
          view = open()
          ref = Process.monitor(view.pid)

          for filter <- ["#", "+/floor-1/#", "building-7/#", ""], do: set_filter(view, filter)
          render_click(view, "expand_node", %{"node" => "building-7"})
          broadcast({:mqtt_lens, :batch, [store!(long_name("building-7/floor-7/device-7/"))]})
          wait_for_tick(view)
          refute_received {:DOWN, ^ref, :process, _pid, _reason}
          view
        end)

      assert %{nodes: nodes, more: more} = tree(view)
      assert length(nodes) == @max_children
      assert more == 25_040 - @max_children
      assert %{branch: %{nodes: [_ | _]}} = Enum.find(nodes, &(&1.node == "building-7"))

      # The static page runs in the test process.
      refute view.pid in cost.reads
      refute test_pid in cost.reads
      :erlang.garbage_collect(view.pid)
      assert binary_bytes(view.pid) < 16 * @mebibyte
    end
  end

  # --- the cache process ---------------------------------------------------------------

  describe "the cache process" do
    test "it starts before the endpoint" do
      # The newest child is the first one in the list.
      pids =
        for {_id, pid, _type, _modules} <- Supervisor.which_children(MqttLens.Supervisor), do: pid

      cache = Enum.find_index(pids, &(&1 == Process.whereis(TopicTreeCache)))
      endpoint = Enum.find_index(pids, &(&1 == Process.whereis(MqttLensWeb.Endpoint)))
      assert is_integer(cache) and is_integer(endpoint)
      assert cache > endpoint
    end

    test "an open page works after a restart of the cache" do
      store!("site/a")
      view = open()
      old = Process.whereis(TopicTreeCache)
      Process.exit(old, :kill)
      wait_until(fn -> Process.whereis(TopicTreeCache) not in [nil, old] end)

      store!("lab/a")
      set_filter(view, "")
      assert node_names(view) == ["lab", "site"]
    end

    test "the kept results of many different views have a memory limit" do
      for n <- 1..@max_children, do: store!(long_name("n#{n}-"))
      before = memory()

      # Each result has more than 0.4 MiB of names, so 300 results have more than 120 MiB.
      fetches =
        Task.async(fn ->
          for n <- 1..300 do
            tree = TopicTreeCache.fetch(scope(["#", "other-#{n}/#"]), MapSet.new())
            assert length(tree.nodes) == @max_children
          end

          :ok
        end)

      assert Task.await(fetches, @timeout) == :ok
      assert memory() - before < 64 * @mebibyte
    end

    test "its status shows no topic name and no filter" do
      store!("site/SECRET-topic")
      scope = scope(["#"], ["SECRET-filter/#"])
      assert %{nodes: [_site]} = TopicTreeCache.fetch(scope, MapSet.new(["site"]))

      status = :sys.get_status(TopicTreeCache)
      refute inspect(status, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
    end
  end

  describe "an unknown message to the cache process (T17)" do
    setup do
      # A value in the log at any level counts, so the test lets each level through.
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      # The state also has values that must not be in the log.
      store!("site/SECRET-topic")
      scope = scope(["#"], ["SECRET-filter/#"])
      assert %{nodes: [_site]} = TopicTreeCache.fetch(scope, MapSet.new(["site"]))
      # The form of a fetch, but with no scope.
      message = {:fetch, "SECRET-scope", MapSet.new(["SECRET-node"]), 0}
      %{cache: Process.whereis(TopicTreeCache), message: message}
    end

    test "a call stops it with a fixed reason, and a new cache starts",
         %{cache: cache, message: message} do
      ref = Process.monitor(cache)

      log =
        capture_log(fn ->
          assert {:unexpected_call, {GenServer, :call, _args}} =
                   catch_exit(GenServer.call(cache, message, @timeout))

          assert_receive {:DOWN, ^ref, :process, ^cache, :unexpected_call}, @timeout
          wait_until(fn -> Process.whereis(TopicTreeCache) not in [nil, cache] end)
        end)

      assert log =~ "terminating"
      refute log =~ "SECRET"
      assert_cache_works()
    end

    test "a cast changes nothing", %{cache: cache, message: message} do
      assert_ignored(cache, fn -> GenServer.cast(cache, message) end)
    end

    test "a message changes nothing", %{cache: cache, message: message} do
      assert_ignored(cache, fn -> send(cache, message) end)
    end
  end

  # The cache stays the same process with the same state, and the log has no value.
  defp assert_ignored(cache, send_fun) do
    ref = Process.monitor(cache)
    state = :sys.get_state(cache, @timeout)

    log =
      capture_log(fn ->
        send_fun.()
        # The cache handled the message before this call.
        assert :sys.get_state(cache, @timeout) == state
      end)

    refute log =~ "SECRET"
    assert_cache_works()
    assert Process.whereis(TopicTreeCache) == cache
    refute_received {:DOWN, ^ref, :process, _pid, _reason}
  end

  defp assert_cache_works do
    store!("lab/after")
    scope = scope(["#"])
    assert TopicTreeCache.fetch(scope, MapSet.new(["lab"])) == reference(scope, ["lab"])
  end

  # --- pages ---------------------------------------------------------------------------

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

  defp put_marker(_context) do
    store!(@marker)
    :ok
  end

  # A new session for each call, so each page is a page of an other user or browser.
  defp conn_for(scope, sub),
    do: logged_in_conn(create_session!(%{sub: sub, scope: scope}))

  defp open(scope \\ scope(["#"]), sub \\ "user-1") do
    {:ok, view, _html} = live(conn_for(scope, sub), "/")
    view
  end

  defp static_page(scope), do: scope |> conn_for(new_sub()) |> get("/") |> html_response(200)

  # A user has at most 5 sessions.
  defp new_sub, do: "user-#{System.unique_integer([:positive])}"

  defp set_filter(view, filter), do: render_submit(view, "set_filter", %{"filter" => filter})

  defp assigns(view), do: :sys.get_state(view.pid, @timeout).socket.assigns
  defp tree(view), do: assigns(view).tree
  defp node_names(view), do: Enum.map(tree(view).nodes, & &1.node)

  # Stores one message and returns its batch item.
  defp store!(topic) do
    {:ok, seq} = Store.put(%{topic: topic, payload: "1", retain: false, qos: 0})
    {topic, seq}
  end

  # New topics until the test sends :stop.
  defp store_until_stop(n) do
    store!("lab/w#{n}")

    receive do
      :stop -> :ok
    after
      0 -> store_until_stop(n + 1)
    end
  end

  defp long_name(start), do: start <> String.duplicate("x", 1_000 - byte_size(start))

  # The broadcast is in the mailbox of each page when this returns.
  defp broadcast(message),
    do: :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, @dispatcher_topic, message)

  defp batch(view, items) do
    broadcast({:mqtt_lens, :batch, items})
    _ = assigns(view)
    :ok
  end

  # The page handled all messages before this call and has no open tree change.
  defp wait_for_tick(view), do: wait_until(fn -> assigns(view).tree_timer == nil end)

  defp queue_len(pid) do
    {:message_queue_len, n} = Process.info(pid, :message_queue_len)
    n
  end

  # A long limit: it is only for a test that fails.
  defp wait_until(fun, tries \\ 4_000) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not true after 20 s")

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end

  # --- memory --------------------------------------------------------------------------

  defp memory do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    :erlang.memory(:total)
  end

  # The bytes of the binaries that the process refers to.
  defp binary_bytes(pid) do
    {:binary, binaries} = Process.info(pid, :binary)
    binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  # --- cost ----------------------------------------------------------------------------

  defp cost(fun), do: fun |> with_cost() |> elem(1)

  # The result of `fun`, and the cost in all processes while it runs: `reads` has the pid of
  # each call of `Store.topics/0`, `checks` is the number of access checks of the marker.
  defp with_cost(fun) do
    collector = spawn_link(fn -> collect([]) end)
    session = :trace.session_create(:topics_live_tree_cost, collector, [])

    try do
      for module <- [Store, Authz], do: {:module, ^module} = Code.ensure_loaded(module)
      assert :trace.function(session, {Store, :topics, 0}, true, [:local]) == 1
      marker = [{[:_, @marker], [], []}]
      assert :trace.function(session, {Authz, :visible?, 2}, marker, [:local]) == 1
      :trace.process(session, :all, true, [:call])

      result = fun.()

      ref = :trace.delivered(session, :all)
      assert_receive {:trace_delivered, :all, ^ref}, @timeout
      send(collector, {:calls, self()})
      assert_receive {:calls, ^collector, calls}, @timeout

      {result,
       %{
         reads: for({pid, {Store, :topics, []}} <- calls, do: pid),
         checks: Enum.count(calls, &match?({_pid, {Authz, :visible?, _args}}, &1))
       }}
    after
      :trace.session_destroy(session)
    end
  end

  defp collect(calls) do
    receive do
      {:trace, pid, :call, mfa} -> collect([{pid, mfa} | calls])
      {:calls, from} -> send(from, {:calls, self(), Enum.reverse(calls)})
    end
  end

  # For pages with no open node: one build has one read and one check of the marker.
  defp assert_builds(cost, max) do
    assert length(cost.reads) <= max, "#{length(cost.reads)} reads of the topics, not #{max}"
    assert cost.checks <= max, "#{cost.checks} builds of the tree, not #{max}"
  end

  # --- reference -----------------------------------------------------------------------

  # The tree of a direct build, from the rule of the spec: only topics that
  # Authz.visible?/2 permits, at most 500 nodes for each level.
  defp reference(scope, expanded) do
    visible = Enum.filter(Store.topics(), &Authz.visible?(scope, &1))
    levels = Enum.map(visible, &String.split(&1, "/"))
    reference_branch(levels, expanded, [])
  end

  defp reference_branch(topics, expanded, parent) do
    depth = length(parent)

    below =
      for levels <- topics,
          length(levels) > depth and Enum.take(levels, depth) == parent,
          do: Enum.at(levels, depth)

    {shown, rest} = below |> Enum.frequencies() |> Enum.sort() |> Enum.split(@max_children)

    nodes =
      for {level, count} <- shown do
        path = parent ++ [level]
        node = Enum.join(path, "/")
        topic? = path in topics
        expandable? = count > 1 or not topic?
        branch = if expandable? and node in expanded, do: reference_branch(topics, expanded, path)

        %{
          level: level,
          node: node,
          count: count,
          topic?: topic?,
          expandable?: expandable?,
          branch: branch
        }
      end

    %{nodes: nodes, more: length(rest)}
  end

  # --- generators ----------------------------------------------------------------------

  defp user do
    tuple({
      ScopeGenerators.role_maps(),
      ScopeGenerators.user_groups(),
      ScopeGenerators.view_filters()
    })
  end

  defp compile(role_maps, groups, filters \\ []) do
    roles =
      for map <- role_maps do
        {:ok, role} = Role.new(map)
        role
      end

    Enum.reduce(filters, Authz.compile(roles, groups), &narrow!(&2, &1))
  end

  # Every node path of every topic, also of the topics that a scope hides.
  defp all_prefixes(topics) do
    topics
    |> Enum.flat_map(fn topic ->
      levels = String.split(topic, "/")
      for n <- 1..length(levels), do: levels |> Enum.take(n) |> Enum.join("/")
    end)
    |> Enum.uniq()
  end
end
