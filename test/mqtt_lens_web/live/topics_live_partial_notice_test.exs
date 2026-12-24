defmodule MqttLensWeb.TopicsLivePartialNoticeTest do
  @moduledoc """
  Tests of the notice of `MqttLensWeb.TopicsLive` for a subscription that the broker refused in
  part (ml-y05.35.3.4). `test/mqtt_lens/broker_partial_refusal_test.exs` has the contract of the
  state, `Broker.partly_refused?/0`.

  Specs: features/routes.md ("TopicsLive"), features/broker-ingest.md ("Subscriptions").

  ## Contract (the criteria do not name these, the tests fix them)

  `test/mqtt_lens_web/live/topics_live_notice_test.exs` has the contract of `#ingest-notices` and
  of the other notices. It stays valid. This file adds one notice:

    * `data-notice="partly-refused"`: the connection is up, and the broker accepted one subscribe
      root or more and refused one or more.
    * It never shows together with `refused` or `not-connected`. It can show together with
      `topic-limit`.
    * It has a fixed text with no value. Proposal: "The MQTT broker refused a part of the
      subscription. Some topics do not come in."
    * An open page shows a change in at most 5 s, also while it is paused, and also when the
      `Broker` stopped with no message (a kill).

  ## Not fixed by these tests

    * The notice for a `Broker` that is busy while its connection is up.

  The tests use the real `Broker` and `Store` with a fake MQTT client. They read only the page, not
  the state function.

  Not async: the tests replace registered processes and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.FakeMqttClient
  alias MqttLens.Store
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @notice "partly-refused"

  @host "broker-host-77c2.example.org"
  @client_id "lens-client-5e0a"
  @username "lens-user-4b1d"
  @root_a "root-name-5d1e/#"
  @root_b "root-name-9c2a/#"
  @root_c "root-name-3f70/#"
  @roots [@root_a, @root_b, @root_c]

  @accept_all %{}
  @refuse_one %{@root_a => 0x87}
  @refuse_two %{@root_b => 0x80, @root_c => 0x8F}
  @refuse_all Map.new(@roots, &{&1, 0x87})

  @max_topics 7
  @change_ms 5_000
  # A page that waits for a busy Broker with the default call timeout needs more time.
  @open_ms 4_000

  defmodule NullDispatcher do
    @moduledoc false
    # No batch, so a page changes only because of the state.
    def push(_topic, _seq), do: :ok
  end

  setup do
    put_test_env(LiveLimits,
      events_per_second: 100_000,
      sockets_per_session: 1_000,
      sockets_total: 1_000
    )

    put_test_env(TopicsLive, tree_interval_ms: 20)
    put_test_env(:limits, limits())
    start_test_sessions()

    keys = [:byte_budget, :max_payload_bytes, :max_topics, :max_topic_bytes, :history_per_topic]
    limits() |> Map.take(keys) |> Map.to_list() |> start_test_store()

    start_supervised!({FakeMqttClient, test_pid: self()})
    :ok
  end

  # --- processes ---------------------------------------------------------------------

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

  defp limits, do: Limits.load!(%{"limits" => %{"max_topics" => @max_topics}})

  # A Broker with the result `suback` of its first subscribe.
  defp start_with(suback) do
    FakeMqttClient.set_suback(suback)

    args = [
      broker: %{
        host: @host,
        port: 1883,
        tls: false,
        ca_file: nil,
        anonymous: false,
        username: @username,
        password: fn -> "not-a-secret" end,
        protocol_version: "5.0",
        client_id: @client_id,
        subscribe_roots: @roots
      },
      limits: limits(),
      store: Store,
      dispatcher: NullDispatcher,
      client: FakeMqttClient
    ]

    broker = start_supervised!(Supervisor.child_spec({Broker, args}, restart: :temporary))
    assert_receive {:fake_mqtt, :subscribe, _client, _topics}, 2_000
    sync(broker)
    broker
  end

  # A :sys call is handled after all messages that are already in the mailbox.
  defp sync(pid), do: _ = :sys.get_state(pid, 30_000)

  defp client(broker), do: :sys.get_state(broker, 30_000).client

  # The results of all connects from now on.
  defp set_connects(result) do
    results = if result == :ok, do: [], else: List.duplicate(result, 10_000)
    Agent.update(FakeMqttClient.Control, &%{&1 | connect_results: results})
  end

  # The connection ends. All new attempts fail.
  defp lose_connection(broker) do
    set_connects({:error, :econnrefused})
    client = client(broker)
    ref = Process.monitor(client)
    FakeMqttClient.server_disconnect(client, 0x8B)
    assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 2_000
    sync(broker)
  end

  # A new connection with the result `suback`, now and not at the end of the backoff. The
  # message is the one of the reconnect timer.
  defp reconnect(broker, suback) do
    if client(broker), do: lose_connection(broker)
    FakeMqttClient.set_suback(suback)
    set_connects(:ok)
    send(broker, :reconnect)
    sync(broker)
  end

  defp publish(broker, topics) do
    client = client(broker)
    for topic <- topics, do: FakeMqttClient.publish(client, topic, "1")
    sync(broker)
  end

  # One topic more than the limit.
  defp fill_store(broker) do
    publish(broker, for(n <- 1..(@max_topics + 1), do: "root-name-9c2a/n#{n}"))
    assert Store.stats().topics == @max_topics
  end

  # --- pages -------------------------------------------------------------------------

  defp conn_for(scope) do
    sub = "user-#{System.unique_integer([:positive])}"
    logged_in_conn(create_session!(%{sub: sub, scope: scope}))
  end

  defp static_html(scope \\ scope(["#"])),
    do: scope |> conn_for() |> get("/") |> html_response(200)

  # The page and the notices of its first render with a socket.
  defp open(scope \\ scope(["#"])) do
    {:ok, view, html} = live(conn_for(scope), "/")
    {view, notices(html)}
  end

  # The names of the notices, sorted. Each notice must be in the one status element. Each read
  # of a page checks criterion 2: one notice at most about the connection.
  defp notices(html) do
    page = LazyHTML.from_document(html)
    region = LazyHTML.query(page, "#ingest-notices[role='status']")
    assert Enum.count(region) == 1, "expected one #ingest-notices with role=status"

    names = region |> LazyHTML.query("[data-notice]") |> LazyHTML.attribute("data-notice")
    all = page |> LazyHTML.query("[data-notice]") |> LazyHTML.attribute("data-notice")
    assert names == all, "a notice is not in #ingest-notices"

    connection = names -- ["topic-limit"]
    assert length(connection) <= 1, "together on the page: #{inspect(connection)}"
    Enum.sort(names)
  end

  defp notice_text(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("#ingest-notices [data-notice='#{@notice}']")
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp assert_change(view, expected) do
    deadline = System.monotonic_time(:millisecond) + @change_ms
    wait_for_notices(view, expected, deadline)
  end

  defp wait_for_notices(view, expected, deadline) do
    shown = view |> render() |> notices()

    cond do
      shown == expected ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("after #{@change_ms} ms: expected #{inspect(expected)}, got #{inspect(shown)}")

      true ->
        Process.sleep(20)
        wait_for_notices(view, expected, deadline)
    end
  end

  # A new static page and a new page with a socket show `expected` at once.
  defp assert_new_pages(expected) do
    assert notices(static_html()) == expected, "static render"
    {_view, shown} = open()
    assert shown == expected, "first render with a socket"
  end

  # --- criteria 1 and 2: the first render ----------------------------------------------

  describe "the first render, static and with a socket (criteria 1 and 2)" do
    test "has the notice when the broker refuses one or two of the three roots" do
      broker = start_with(@refuse_one)
      assert_new_pages([@notice])
      reconnect(broker, @refuse_two)
      assert_new_pages([@notice])
    end

    test "has only the notice of the other state when the state is not partly refused" do
      broker = start_with(@refuse_one)
      assert_new_pages([@notice])

      lose_connection(broker)
      assert_new_pages(["not-connected"])
      reconnect(broker, @refuse_all)
      assert_new_pages(["refused"])
      reconnect(broker, @accept_all)
      assert_new_pages([])
    end

    test "has two notices when the Store is also full" do
      broker = start_with(@refuse_one)
      fill_store(broker)
      assert_new_pages([@notice, "topic-limit"])
    end

    test "has the notice and the topics of the accepted roots" do
      broker = start_with(@refuse_one)
      publish(broker, ["root-name-9c2a/x"])

      html = static_html()
      assert notices(html) == [@notice]
      assert html =~ ~s(data-tree-node="root-name-9c2a")
    end
  end

  # --- criterion 2: an open page -------------------------------------------------------

  describe "an open page changes with no reload (criterion 2)" do
    test "after each reconnect with a different result" do
      broker = start_with(@accept_all)
      {view, []} = open()

      for {suback, expected} <- [
            {@refuse_one, [@notice]},
            {@accept_all, []},
            {@refuse_two, [@notice]},
            {@refuse_all, ["refused"]},
            {@refuse_one, [@notice]},
            {@accept_all, []}
          ] do
        reconnect(broker, suback)
        assert_change(view, expected)
      end
    end

    test "when the connection is lost and comes back with the same result" do
      broker = start_with(@refuse_one)
      {view, [@notice]} = open()

      lose_connection(broker)
      assert_change(view, ["not-connected"])
      reconnect(broker, @refuse_one)
      assert_change(view, [@notice])
    end

    test "when the Broker is killed and a new one starts" do
      broker = start_with(@refuse_one)
      {view, [@notice]} = open()

      ref = Process.monitor(broker)
      Process.exit(broker, :kill)
      assert_receive {:DOWN, ^ref, :process, ^broker, :killed}, 2_000
      assert_change(view, ["not-connected"])

      start_with(@refuse_two)
      assert_change(view, [@notice])
    end

    test "while the page is paused" do
      broker = start_with(@accept_all)
      {view, []} = open()
      render_click(view, "pause", %{})

      reconnect(broker, @refuse_one)
      assert_change(view, [@notice])
      reconnect(broker, @accept_all)
      assert_change(view, [])
    end
  end

  # --- criterion 3 -------------------------------------------------------------------

  describe "the notice has no data (criterion 3)" do
    test "the text is the same for each partial result and each user" do
      broker = start_with(@refuse_one)
      no_topic = scope(["other/topic"])

      texts =
        for suback <- [@refuse_one, @refuse_two, %{@root_b => 0x80}],
            scope <- [scope(["#"]), no_topic] do
          reconnect(broker, suback)
          {view, [@notice]} = open(scope)

          for html <- [static_html(scope), render(view)] do
            for value <- ["root-name", @host, @client_id, @username, "subscribe_denied"],
                do: refute(html =~ value, "#{value} is in the page")

            text = notice_text(html)
            assert text != "", "no notice"
            # No number of roots and no reason code.
            refute text =~ ~r/\d/
            text
          end
        end

      assert [_one] = texts |> List.flatten() |> Enum.uniq()
    end
  end

  # --- criterion 4 -------------------------------------------------------------------

  describe "the page never waits for the Broker (criterion 4)" do
    test "with a partly refused Broker that does not run it opens, and an open page works" do
      broker = start_with(@refuse_one)
      {old_view, [@notice]} = open()
      :ok = :sys.suspend(broker)

      {time, {static, shown, new_view}} =
        :timer.tc(
          fn ->
            static = notices(static_html())
            {view, shown} = open()
            {static, shown, view}
          end,
          :millisecond
        )

      assert time < @open_ms, "the page opened after #{time} ms"
      for names <- [static, shown], do: assert(names in [[@notice], ["not-connected"]])
      for view <- [old_view, new_view], do: assert(render_click(view, "pause", %{}) =~ "resume")
      :ok = :sys.resume(broker)
    end
  end

  # --- criterion 6 -------------------------------------------------------------------

  describe "a change of the state (criterion 6)" do
    test "does not build the topic tree" do
      broker = start_with(@accept_all)
      publish(broker, ["root-name-9c2a/x"])
      {view, []} = open()
      tree = tree(view)

      # The page got no batch for this topic. A new build would show it.
      put_message!("new/topic", "1")

      with_topic_reads(fn reads ->
        reconnect(broker, @refuse_one)
        assert_change(view, [@notice])
        reconnect(broker, @accept_all)
        assert_change(view, [])

        # More than two intervals of the tree, so a tick of the page had time to run.
        Process.sleep(100)
        sync(view.pid)
        assert reads.() == 0
        assert tree(view) == tree

        # The count works: a new filter needs the list of the topics.
        render_submit(view, "set_filter", %{"filter" => "new/#"})
        assert reads.() == 1
      end)
    end
  end

  defp tree(view), do: :sys.get_state(view.pid).socket.assigns.tree

  # Gives `fun` a function that returns the number of the calls of `Store.topics/0` in all
  # processes since the last count. Each build of the tree has one call.
  defp with_topic_reads(fun) do
    session = :trace.session_create(:topics_live_partial_notice, self(), [])

    try do
      {:module, Store} = Code.ensure_loaded(Store)
      assert :trace.function(session, {Store, :topics, 0}, true, [:local]) == 1
      :trace.process(session, :all, true, [:call])

      fun.(fn ->
        ref = :trace.delivered(session, :all)
        assert_receive {:trace_delivered, :all, ^ref}, 5_000
        count_reads(0)
      end)
    after
      :trace.session_destroy(session)
    end
  end

  defp count_reads(count) do
    receive do
      {:trace, _pid, :call, {Store, :topics, []}} -> count_reads(count + 1)
    after
      0 -> count
    end
  end

  # --- criteria 1 and 6: the text ------------------------------------------------------

  describe "the text (criteria 1 and 6)" do
    test "says that a part is refused and that some topics do not come in" do
      start_with(@refuse_one)
      text = notice_text(static_html())

      assert text =~ ~r/\brefused\b/i
      assert text =~ ~r/\bpart\b/i
      assert text =~ ~r/\bsome topics\b.*\bnot\b/i
      # This is the text of the notice "refused".
      refute text =~ ~r/\bno topics\b/i

      # The rules of Simplified Technical English that a test can check: full sentences of at
      # most 20 words, and no contraction.
      assert String.ends_with?(text, ".")
      refute text =~ ~r/['’]/u

      for sentence <- String.split(text, ".", trim: true),
          do: assert(length(String.split(sentence)) <= 20, "too long: #{sentence}")
    end
  end
end
