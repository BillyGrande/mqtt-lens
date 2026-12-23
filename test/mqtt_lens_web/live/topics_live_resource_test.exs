defmodule MqttLensWeb.TopicsLiveResourceTest do
  @moduledoc """
  Resource tests of `MqttLensWeb.TopicsLive` (ml-dek.4, criteria 6 and 7, and the mailbox
  part of criterion 9). `topics_live_updates_test.exs` has the contract of the selectors, the
  messages and the option `tree_interval_ms`.

  Spec: architecture/resource-safety.md ("Process limits (T6, T8)").

  ## Contract

    * At each batch (when not paused) the LiveView calls `MqttLens.Dispatcher.overloaded?/0`.
      When it is `true`, the LiveView calls `MqttLens.Dispatcher.drain/0` and does a resync:
      the tree and the detail come from the Store and the message list is empty. It does not
      read the topics of the dropped batches.
    * A connected mount sets `max_heap_size` to about 64 MiB. The `size` of the flag is in
      words, not in bytes: `div(64 * 1024 * 1024, :erlang.system_info(:wordsize))`. `kill` and
      `error_logger` are `true`.

  ## How a test makes the LiveView overloaded

  `:sys.suspend(view.pid)` stops the LiveView, as a slow LiveView does. Then the test
  broadcasts more than 50 batches, so they stay in the mailbox. After `:sys.resume/1` the
  LiveView handles the first batch with more than 50 messages in its mailbox, and the real
  `Dispatcher.overloaded?/0` is `true`. There is no option and no test hook for this.

  ## Not fixed by these tests

  If a paused LiveView calls `overloaded?/0` and `drain/0`, and if the static render or a
  LiveView over the socket limit sets `max_heap_size`.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`, and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Dispatcher
  alias MqttLens.Store
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  @dispatcher_topic "mqtt_lens:messages"

  setup do
    original = Application.fetch_env(:mqtt_lens, TopicsLive)
    Application.put_env(:mqtt_lens, TopicsLive, tree_interval_ms: 10)

    on_exit(fn ->
      case original do
        {:ok, old} -> Application.put_env(:mqtt_lens, TopicsLive, old)
        :error -> Application.delete_env(:mqtt_lens, TopicsLive)
      end
    end)

    start_test_sessions()
    start_test_store()
    :ok
  end

  # --- helpers -----------------------------------------------------------------------

  defp open do
    token = create_session!(%{scope: scope(["#"], ["hidden-zone/#"])})
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    view
  end

  defp put_item!(topic, payload), do: {topic, put_message!(topic, payload).seq}

  defp broadcast(items) do
    :ok =
      Phoenix.PubSub.broadcast(
        MqttLens.PubSub,
        @dispatcher_topic,
        {:mqtt_lens, :batch, items}
      )
  end

  defp queue_len(view) do
    {:message_queue_len, n} = Process.info(view.pid, :message_queue_len)
    n
  end

  # Broadcasts one batch for each item while the LiveView does not run.
  # Returns the length of the mailbox before the LiveView runs again.
  defp broadcast_while_busy(view, items) do
    :ok = :sys.suspend(view.pid)
    for item <- items, do: broadcast([item])
    queued = queue_len(view)
    :ok = :sys.resume(view.pid)
    queued
  end

  defp sync(view), do: :sys.get_state(view.pid)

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

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp message_topics(html) do
    refute Enum.empty?(query(html, "#message-list")), "expected #message-list in: #{html}"

    for topic <- query(html, "#message-list > [data-message] [data-message-topic]"),
        do: topic |> LazyHTML.text() |> String.trim()
  end

  defp root_count(html, node) do
    html
    |> query("#topic-tree [data-tree-node='#{node}'] [data-tree-count]")
    |> LazyHTML.text()
    |> String.trim()
  end

  # The calls of the Dispatcher helpers and of the Store in the LiveView process.
  defp calls(view, fun) do
    session = :trace.session_create(:topics_live_resource_probe, self(), [])

    try do
      for mfa <- [{Dispatcher, :overloaded?, 0}, {Dispatcher, :drain, 0}, {Store, :_, :_}] do
        {:module, _} = mfa |> elem(0) |> Code.ensure_loaded()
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

  defp count_calls(calls, fun), do: Enum.count(calls, &match?({Dispatcher, ^fun, []}, &1))

  defp topic_reads(calls),
    do: for({Store, fun, [topic]} <- calls, fun in [:last, :history, :count], do: topic)

  # --- criterion 6: overload ------------------------------------------------------------

  describe "mailbox overload (criterion 6)" do
    test "more than 50 waiting batches are dropped and the page does a resync" do
      put_item!("sel/topic", "first-message")
      view = open()
      render_click(view, "select_topic", %{"topic" => "sel/topic"})
      broadcast([put_item!("old/topic", "x")])
      sync(view)
      assert message_topics(render(view)) == ["old/topic"]

      items = for n <- 1..100, do: put_item!("flood/n#{n}", "x")
      last = put_item!("sel/topic", "last-message")
      hidden = put_item!("hidden-zone/a", "HIDDEN-PAYLOAD-4711")

      calls =
        calls(view, fn ->
          assert broadcast_while_busy(view, items ++ [last, hidden]) > 50
          sync(view)
        end)

      assert count_calls(calls, :overloaded?) >= 1
      assert count_calls(calls, :drain) == 1
      # At most the batch that was in work (one item) was read.
      assert calls |> topic_reads() |> Enum.count(&String.starts_with?(&1, "flood/")) <= 1
      refute "hidden-zone/a" in topic_reads(calls)

      html = render(view)
      assert message_topics(html) == []
      assert html |> query("#detail-payload") |> LazyHTML.text() =~ "last-message"
      wait_until(fn -> root_count(render(view), "flood") == "100" end)
      wait_until(fn -> queue_len(view) == 0 end)
      refute render(view) =~ "HIDDEN-PAYLOAD-4711"
      refute render(view) =~ "hidden-zone"
    end

    test "a few waiting batches are not an overload: no message is lost" do
      view = open()
      items = for n <- 1..20, do: put_item!("few/n#{n}", "x")

      calls =
        calls(view, fn ->
          assert broadcast_while_busy(view, items) in 20..50
          sync(view)
        end)

      assert count_calls(calls, :overloaded?) >= 1
      assert count_calls(calls, :drain) == 0
      assert message_topics(render(view)) == for(n <- 20..1//-1, do: "few/n#{n}")
    end

    test "the mailbox of a slow LiveView does not grow over many batches" do
      view = open()
      items = for n <- 1..100, do: put_item!("flood/n#{n}", "x")
      rounds = 10

      calls =
        calls(view, fn ->
          for _ <- 1..rounds do
            # The LiveView starts each round with an empty mailbox.
            assert broadcast_while_busy(view, items) <= 110
            sync(view)
            wait_until(fn -> queue_len(view) == 0 end)
          end
        end)

      assert count_calls(calls, :drain) == rounds
      # 1 000 batches cause at most one topic read in each round.
      assert length(topic_reads(calls)) <= rounds

      broadcast([put_item!("after/storm", "x")])
      sync(view)
      assert message_topics(render(view)) == ["after/storm"]
    end
  end

  # --- criterion 9: the mailbox while paused ------------------------------------------------

  test "while paused the LiveView takes and drops the batches (criterion 9)" do
    view = open()
    broadcast([put_item!("before/pause", "x")])
    sync(view)
    render_click(view, "pause", %{})
    items = for n <- 1..200, do: put_item!("flood/n#{n}", "x")

    calls =
      calls(view, fn ->
        for item <- items, do: broadcast([item])
        sync(view)
        wait_until(fn -> queue_len(view) == 0 end)
      end)

    assert topic_reads(calls) == []
    assert message_topics(render(view)) == ["before/pause"]
  end

  # --- criterion 7: the heap limit ------------------------------------------------------------

  describe "memory" do
    test "the LiveView has a heap limit of about 64 MiB, in words (criterion 7)" do
      view = open()
      {:garbage_collection, info} = Process.info(view.pid, :garbage_collection)
      limit = info[:max_heap_size]

      assert %{kill: true, error_logger: true} = limit
      mebibytes = limit.size * :erlang.system_info(:wordsize) / (1024 * 1024)
      assert_in_delta mebibytes, 64, 4
    end

    test "the LiveView does not keep the messages of the list" do
      view = open()
      items = for n <- 1..100, do: put_item!("closed/leaf-#{n}", "payload-marker")
      broadcast(items)
      sync(view)
      assert length(message_topics(render(view))) == 100

      wait_until(fn -> root_count(render(view), "closed") == "100" end)
      assigns = inspect(sync(view).socket.assigns, limit: :infinity, printable_limit: :infinity)
      refute assigns =~ "leaf-7"
      refute assigns =~ "payload-marker"
    end
  end
end
