defmodule MqttLensWeb.TopicsLiveNoticeTest do
  @moduledoc """
  Tests of the notices of `MqttLensWeb.TopicsLive` about the ingest (ml-y05.35.3.3): the app is
  not connected to the broker, the broker refused the subscription, or the topic limit is
  reached. `test/mqtt_lens/broker_status_test.exs` has the contract of `Broker.status/0` and of
  the change message.

  Specs: features/routes.md ("TopicsLive"), features/broker-ingest.md.

  ## Contract (the criteria do not name these, the tests fix them)

    * The page always has one element `#ingest-notices` with `role="status"`. It is empty when
      the state is good. It must be there before a notice comes, because a screen reader reads
      only a change in an element that it knows.
    * In it, each notice is one element with the attribute `data-notice`:
        * `not-connected`: `Broker.status/0` is `:not_connected`.
        * `refused`: `Broker.status/0` is `:refused`. There is then no `not-connected`.
        * `topic-limit`: the `Store` has `max_topics` topics and the app dropped a new topic. It
          can show together with one of the other two. It does not go away when only the
          connection or the `Broker` process is new: the `Store` is still full.
    * Each notice has a fixed text with no value. Proposal:
        * "The app is not connected to the MQTT broker. The data on this page can be old."
        * "The MQTT broker refused the subscription. No topics come in."
        * "The topic limit is reached. New topics do not show."
    * An open page shows a change in at most 5 s, also while it is paused, and also when the
      `Broker` stopped with no message (a kill). So the page must also read the state again from
      time to time.
    * `max_topics` is the value of the app env `:limits`, or the default of
      `MqttLens.Config.Limits`. The tests start the `Store` and the `Broker` with the same value.

  ## Not fixed by these tests

    * If `topic-limit` shows when the `Store` has exactly `max_topics` topics and no topic was
      dropped.
    * The notice for a `Broker` that is busy while its connection is up.

  The tests use the real `Broker` and `Store` with a fake MQTT client.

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

  @host "broker-host-77c2.example.org"
  @client_id "lens-client-5e0a"
  @username "lens-user-4b1d"
  @root "root-name-5d1e/#"
  @reason_text "reason-text-3b9f"

  @max_topics 7
  @change_ms 5_000
  # A page that waits for a busy Broker with the default call timeout needs more time.
  @open_ms 4_000

  defmodule NullDispatcher do
    @moduledoc false
    # No batch, so a page changes only because of the state.
    def push(_topic, _seq), do: :ok
  end

  defmodule BlockedClient do
    @moduledoc false
    # The connect does not end.
    @behaviour MqttLens.Broker.Client

    @impl true
    def connect(_opts), do: Process.sleep(:infinity)

    @impl true
    def subscribe(_client, _topics), do: {:error, :closed}

    @impl true
    def disconnect(_client), do: :ok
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
    start_store()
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

  defp start_store do
    keys = [:byte_budget, :max_payload_bytes, :max_topics, :max_topic_bytes, :history_per_topic]
    limits() |> Map.take(keys) |> Map.to_list() |> start_test_store()
  end

  defp start_broker(client_module \\ FakeMqttClient) do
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
        subscribe_roots: [@root]
      },
      limits: limits(),
      store: Store,
      dispatcher: NullDispatcher,
      client: client_module
    ]

    # The BlockedClient does not let the Broker stop on a shutdown.
    start_supervised!(
      Supervisor.child_spec({Broker, args}, restart: :temporary, shutdown: :brutal_kill)
    )
  end

  defp start_connected do
    broker = start_broker()
    %{broker: broker, client: await_client(broker)}
  end

  # A :sys call is handled after all messages that are already in the mailbox.
  defp sync(pid), do: _ = :sys.get_state(pid, 30_000)

  defp await_client(broker) do
    assert_receive {:fake_mqtt, :subscribe, client, _topics}, 2_000
    sync(broker)
    client
  end

  # The results of all connects from now on.
  defp set_connects(result) do
    results = if result == :ok, do: [], else: List.duplicate(result, 10_000)
    Agent.update(FakeMqttClient.Control, &%{&1 | connect_results: results})
  end

  # The connection ends. All new attempts fail with `reason`.
  defp lose_connection(%{broker: broker, client: client}, reason \\ :econnrefused) do
    set_connects({:error, reason})
    ref = Process.monitor(client)
    FakeMqttClient.server_disconnect(client, 0x8B, %{"Reason-String": @reason_text})
    assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 2_000
    sync(broker)
  end

  # The next attempt now, and not at the end of the backoff. The message is the one of the
  # reconnect timer.
  defp try_again(broker) do
    send(broker, :reconnect)
    sync(broker)
  end

  # The connection ends. The broker refuses all roots of the new connections.
  defp refuse(%{broker: broker} = connection) do
    FakeMqttClient.set_suback(%{@root => 0x87})
    lose_connection(connection)
    set_connects(:ok)
    try_again(broker)
  end

  # The connection comes back. Returns it.
  defp recover(broker) do
    flush_client_messages()
    FakeMqttClient.set_suback(%{})
    set_connects(:ok)
    try_again(broker)
    # An attempt of the timer that was refused can come first.
    %{broker: broker, client: :sys.get_state(broker).client}
  end

  defp flush_client_messages do
    receive do
      message when elem(message, 0) == :fake_mqtt -> flush_client_messages()
    after
      0 -> :ok
    end
  end

  defp publish(%{broker: broker, client: client}, numbers) do
    for n <- numbers, do: FakeMqttClient.publish(client, "site/n#{n}", "1")
    sync(broker)
  end

  # One topic more than the limit.
  defp fill_store(connection) do
    publish(connection, 1..(@max_topics + 1))
    assert Store.stats().topics == @max_topics
    assert Store.last("site/n#{@max_topics + 1}") == nil
  end

  defp kill_broker(broker) do
    ref = Process.monitor(broker)
    Process.exit(broker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^broker, :killed}, 2_000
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

  # The names of the notices, sorted. The test fails when the status element is missing.
  defp notices(html) do
    page = LazyHTML.from_document(html)
    region = LazyHTML.query(page, "#ingest-notices[role='status']")
    assert Enum.count(region) == 1, "expected one #ingest-notices with role=status in: #{html}"

    names = region |> LazyHTML.query("[data-notice]") |> LazyHTML.attribute("data-notice")
    all = page |> LazyHTML.query("[data-notice]") |> LazyHTML.attribute("data-notice")
    assert names == all, "a notice is not in #ingest-notices"
    if names == [], do: assert(region |> LazyHTML.text() |> String.trim() == "")
    Enum.sort(names)
  end

  defp notice_text(html, name) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("#ingest-notices [data-notice='#{name}']")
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

  describe "the first render, static and with a socket" do
    test "has no notice when the app is connected and the Store has space" do
      connection = start_connected()
      publish(connection, 1..(@max_topics - 1))
      assert_new_pages([])
    end

    test "has the notice not-connected" do
      lose_connection(start_connected())
      assert_new_pages(["not-connected"])
    end

    test "has the notice refused, and not also not-connected" do
      refuse(start_connected())
      assert_new_pages(["refused"])
    end

    test "has the notice topic-limit" do
      fill_store(start_connected())
      assert_new_pages(["topic-limit"])
    end

    test "has two notices when the Store is full and the connection is lost" do
      connection = start_connected()
      fill_store(connection)
      lose_connection(connection)
      assert_new_pages(["not-connected", "topic-limit"])
    end

    test "has the notice topic-limit also after a new connection and with a new Broker" do
      connection = start_connected()
      fill_store(connection)
      lose_connection(connection)
      %{broker: broker} = recover(connection.broker)
      assert_new_pages(["topic-limit"])

      kill_broker(broker)
      flush_client_messages()
      start_connected()
      assert_new_pages(["topic-limit"])
    end
  end

  # --- criterion 2: an open page -------------------------------------------------------

  describe "an open page changes with no reload (criterion 2)" do
    test "when the connection is lost and comes back" do
      connection = start_connected()
      {view, []} = open()

      lose_connection(connection)
      assert_change(view, ["not-connected"])
      recover(connection.broker)
      assert_change(view, [])
    end

    test "when the broker refuses the subscription and then accepts it" do
      connection = start_connected()
      {view, []} = open()

      refuse(connection)
      assert_change(view, ["refused"])
      recover(connection.broker)
      assert_change(view, [])
    end

    test "when the topic limit is reached and a new Store starts" do
      connection = start_connected()
      {view, []} = open()

      fill_store(connection)
      assert_change(view, ["topic-limit"])

      # As the ingest supervisor does it: a new Store and then a new Broker.
      :ok = stop_supervised(Broker)
      :ok = stop_supervised(Store)
      flush_client_messages()
      start_store()
      start_connected()
      assert_change(view, [])
    end

    test "when the Broker is killed and a new one starts" do
      %{broker: broker} = start_connected()
      {view, []} = open()

      kill_broker(broker)
      assert_change(view, ["not-connected"])
      flush_client_messages()
      start_connected()
      assert_change(view, [])
    end

    test "while the page is paused" do
      connection = start_connected()
      {view, []} = open()
      render_click(view, "pause", %{})

      lose_connection(connection)
      assert_change(view, ["not-connected"])
      connection = recover(connection.broker)
      assert_change(view, [])
      fill_store(connection)
      assert_change(view, ["topic-limit"])
    end
  end

  # --- criterion 3: no data in the notice ----------------------------------------------

  describe "the notice has no data (criterion 3)" do
    # Names that only the config or the broker has, and the reduced reasons of the log.
    @forbidden [
      @host,
      @client_id,
      @username,
      @reason_text,
      "root-name-5d1e",
      "econnrefused",
      "nxdomain",
      "not_authorized",
      "subscribe_denied",
      "tls_error"
    ]

    defp assert_no_data(html, name) do
      text = notice_text(html, name)
      assert text != "", "no notice #{name}"
      # No number of topics, no limit, no port and no reason code.
      refute text =~ ~r/\d/
      for value <- @forbidden, do: refute(html =~ value, "#{value} is in the page")
      text
    end

    test "not-connected has the same text for each reason, with no part of it" do
      connection = start_connected()
      lose_connection(connection)

      texts =
        for reason <- [
              :nxdomain,
              {:tls_alert, {:unknown_ca, String.to_charlist(@reason_text)}},
              {:unauthorized_client, %{"Reason-String": @reason_text}},
              {:other, @host}
            ] do
          set_connects({:error, reason})
          try_again(connection.broker)
          {view, ["not-connected"]} = open()
          text = assert_no_data(static_html(), "not-connected")
          assert assert_no_data(render(view), "not-connected") == text
          text
        end

      assert [_one] = Enum.uniq(texts)
    end

    test "refused does not name the root" do
      refuse(start_connected())
      {view, ["refused"]} = open()
      assert_no_data(static_html(), "refused")
      assert_no_data(render(view), "refused")
    end

    test "topic-limit has no number and is the same for a user who sees no topic" do
      fill_store(start_connected())
      no_topic = scope(["other/topic"])

      all = assert_no_data(static_html(), "topic-limit")
      assert assert_no_data(static_html(no_topic), "topic-limit") == all

      {view, ["topic-limit"]} = open(no_topic)
      assert assert_no_data(render(view), "topic-limit") == all
      refute render(view) =~ "site"
    end
  end

  # --- criterion 4: the page never waits -----------------------------------------------

  describe "the page never waits for the Broker (criterion 4)" do
    # The notices of the static page and of a new open page, and the page.
    defp open_in_time do
      {time, result} =
        :timer.tc(
          fn ->
            static = notices(static_html())
            {view, shown} = open()
            {static, shown, view}
          end,
          :millisecond
        )

      assert time < @open_ms, "the page opened after #{time} ms"
      result
    end

    test "with no Broker it shows not-connected" do
      assert Process.whereis(Broker) == nil
      assert {["not-connected"], ["not-connected"], _view} = open_in_time()
    end

    test "with a Broker that waits for a connect it shows not-connected" do
      broker = start_broker(BlockedClient)
      assert {["not-connected"], ["not-connected"], view} = open_in_time()

      # The page still handles an event.
      assert render_click(view, "pause", %{}) =~ "resume"
      assert Process.alive?(broker)
    end

    test "with a connected Broker that does not run it opens, and an open page works" do
      %{broker: broker} = start_connected()
      {old_view, []} = open()
      :ok = :sys.suspend(broker)

      assert {static, shown, new_view} = open_in_time()
      for names <- [static, shown], do: assert(names in [[], ["not-connected"]])
      for view <- [old_view, new_view], do: assert(render_click(view, "pause", %{}) =~ "resume")
      :ok = :sys.resume(broker)
    end

    test "an open page does not stop when the Broker and the Store stop" do
      start_connected()
      {view, []} = open()
      ref = Process.monitor(view.pid)

      :ok = stop_supervised(Broker)
      :ok = stop_supervised(Store)
      assert_change(view, ["not-connected"])
      refute_received {:DOWN, ^ref, :process, _pid, _reason}
    end
  end

  # --- criterion 5: no build of the tree -----------------------------------------------

  describe "a change of the state (criterion 5)" do
    test "does not build the topic tree" do
      connection = start_connected()
      publish(connection, 1..2)
      {view, []} = open()
      tree = assigns(view).tree

      # The page got no batch for this topic. A new build would show it.
      put_message!("new/topic", "1")

      with_topic_reads(fn reads ->
        lose_connection(connection)
        assert_change(view, ["not-connected"])
        FakeMqttClient.set_suback(%{@root => 0x87})
        set_connects(:ok)
        try_again(connection.broker)
        assert_change(view, ["refused"])
        connection = recover(connection.broker)
        assert_change(view, [])
        fill_store(connection)
        assert_change(view, ["topic-limit"])

        # More than two intervals of the tree, so a tick of the page had time to run.
        Process.sleep(100)
        sync(view.pid)
        assert reads.() == 0
        assert assigns(view).tree == tree

        # The count works: a new filter needs the list of the topics.
        render_submit(view, "set_filter", %{"filter" => "new/#"})
        assert reads.() == 1
        assert render(view) =~ ~s(data-tree-node="new")
      end)
    end
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # Gives `fun` a function that returns the number of the calls of `Store.topics/0` in all
  # processes since the last count. Each build of the tree has one call.
  defp with_topic_reads(fun) do
    session = :trace.session_create(:topics_live_notice, self(), [])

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
    test "not-connected says that the data can be old" do
      text = notice_text(static_html(), "not-connected")
      assert text =~ ~r/\bnot connected\b/i
      assert text =~ ~r/\bold\b/i
      assert_simple(text)
    end

    test "refused says that no topics come in" do
      refuse(start_connected())
      text = notice_text(static_html(), "refused")
      assert text =~ ~r/\brefused\b/i
      assert text =~ ~r/\bno topics\b/i
      assert_simple(text)
    end

    test "topic-limit says that new topics do not show" do
      fill_store(start_connected())
      text = notice_text(static_html(), "topic-limit")
      assert text =~ ~r/\blimit\b/i
      assert text =~ ~r/\bnew topics\b.*\bnot\b/i
      assert_simple(text)
    end
  end

  # The rules of Simplified Technical English that a test can check: full sentences of at
  # most 20 words, and no contraction.
  defp assert_simple(text) do
    assert String.ends_with?(text, ".")
    refute text =~ ~r/['’]/u

    for sentence <- String.split(text, ".", trim: true),
        do: assert(length(String.split(sentence)) <= 20, "too long: #{sentence}")
  end
end
