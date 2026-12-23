defmodule MqttLensWeb.TopicsLiveCountTest do
  @moduledoc """
  Tests of the message count in the topic detail of `MqttLensWeb.TopicsLive` (ml-dek.5,
  criterion 4).

  Specs: features/routes.md ("Message count"), features/authorization.md ("Where the check
  runs"), architecture/supervision-tree.md ("Store").

  ## Contract

    * The detail of a visible topic that exists has one element `#topic-detail #detail-count`.
      Its text has the value of `MqttLens.Store.count/1` as a decimal integer, with no
      separators and no other number. The other text is free.
    * The element is there in each payload view and for an evicted payload.
    * It is not there when no topic is selected and in the "not found" detail (hidden or
      missing topic).
    * `Store.count/1` gets a topic only after `Authz.visible?/2` for the topic.
    * `select_topic` reads the count again. The counts in the tree do not change: they count
      topics.

  Not fixed by these tests: if `set_view` reads the count again. The update of the count when
  a message arrives is part of ml-dek.4.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Authz
  alias MqttLens.Store

  @moduletag :capture_log

  @topic "telemetry/dev/temp"
  @hidden ["telemetry/secrets/key", "internal/zone", "$SYS/broker"]
  # A number that is in no other text of the page.
  @hidden_count 4_321

  setup do
    start_test_sessions()
    :ok
  end

  defp open do
    scope = scope(["telemetry/#"], ["telemetry/secrets/#"])
    {:ok, view, _html} = live(logged_in_conn(create_session!(%{scope: scope})), "/")
    view
  end

  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})

  defp put_times(topic, times), do: for(_ <- 1..times, do: put_message!(topic, "x"))

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp count_shown?(html), do: not Enum.empty?(query(html, "#detail-count"))

  # The one number in the text of the count element.
  defp shown_count(html) do
    found = query(html, "#topic-detail #detail-count")
    assert Enum.count(found) == 1, "expected one #detail-count in: #{html}"
    text = LazyHTML.text(found)
    assert [number] = Regex.scan(~r/\d+/, text), "expected one number in: #{inspect(text)}"
    number |> hd() |> String.to_integer()
  end

  defp detail_html(html), do: html |> query("#topic-detail") |> LazyHTML.to_html()

  describe "the count of a visible topic" do
    test "is the number of stored messages, not of the history entries" do
      start_test_store(history_per_topic: 5)
      put_times(@topic, 1_234)
      put_times("telemetry/dev/hum", 3)
      assert length(Store.history(@topic)) == 5

      view = open()
      refute count_shown?(render(view))

      assert view |> select(@topic) |> shown_count() == 1_234
      assert view |> select("telemetry/dev/hum") |> shown_count() == 3
      assert view |> select(@topic) |> shown_count() == 1_234
    end

    test "is new after a new select_topic" do
      start_test_store()
      put_message!(@topic, "x")
      view = open()
      assert view |> select(@topic) |> shown_count() == 1

      put_message!(@topic, "y")
      assert view |> select(@topic) |> shown_count() == 2
    end

    test "is in each payload view" do
      start_test_store()
      put_times(@topic, 7)
      view = open()
      select(view, @topic)

      for name <- ["json", "hex", "text"] do
        html = render_click(view, "set_view", %{"view" => name})
        assert shown_count(html) == 7, "view #{name}"
      end
    end

    test "is in the detail of an evicted payload" do
      start_test_store(small_store_opts())
      put_times(@topic, 3)
      assert fill_until_evicted!(@topic, "fill").evicted

      html = select(open(), @topic)
      assert Enum.count(query(html, "#detail-evicted")) == 1
      assert shown_count(html) == 3
    end

    test "does not change the counts in the tree" do
      start_test_store()
      put_times(@topic, 7)
      view = open()
      assert view |> select(@topic) |> shown_count() == 7
      assert view |> render() |> query("[data-tree-count]") |> LazyHTML.text() == "1"
    end
  end

  describe "a hidden topic" do
    setup do
      start_test_store()
      put_times(@topic, 2)
      for topic <- @hidden, do: put_times(topic, @hidden_count)
      :ok
    end

    test "gives no count, and the same detail as a missing topic" do
      # Self-check: the Store has the count that must not show.
      for topic <- @hidden, do: assert(Store.count(topic) == @hidden_count)

      view = open()
      missing = select(view, "no/such/topic")
      refute count_shown?(missing)

      for topic <- @hidden do
        # After a visible topic, so an old count must go away too.
        assert view |> select(@topic) |> shown_count() == 2
        html = select(view, topic)

        refute count_shown?(html), "topic #{topic}"
        assert detail_html(html) == detail_html(missing), "topic #{topic}"
        refute html |> LazyHTML.from_fragment() |> LazyHTML.text() =~ "#{@hidden_count}"
      end
    end

    test "gives no count when the view filter hides the selected topic" do
      view = open()
      assert view |> select(@topic) |> shown_count() == 2
      html = render_submit(view, "set_filter", %{"filter" => "telemetry/other/#"})
      refute count_shown?(html)
      refute view |> select(@topic) |> count_shown?()
    end

    test "Store.count/1 gets only a topic that Authz.visible?/2 checked before" do
      view = open()
      session = :trace.session_create(:topics_live_count_probe, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)

      for {module, _fun, _arity} = mfa <- [{Authz, :visible?, 2}, {Store, :count, 1}] do
        {:module, ^module} = Code.ensure_loaded(module)
        assert :trace.function(session, mfa, true, [:local]) > 0, "no #{inspect(mfa)}"
      end

      :trace.process(session, view.pid, true, [:call])
      for topic <- @hidden ++ [@topic], do: select(view, topic)
      render_click(view, "set_view", %{"view" => "hex"})

      calls = traced(session, view.pid)
      counted = for {Store, :count, [topic]} <- calls, uniq: true, do: topic
      assert counted == [@topic]

      check = Enum.find_index(calls, &match?({Authz, :visible?, [_scope, @topic]}, &1))
      read = Enum.find_index(calls, &match?({Store, :count, [@topic]}, &1))
      assert is_integer(check) and check < read
    end
  end

  # The calls of the traced process, in order.
  defp traced(session, pid) do
    ref = :trace.delivered(session, pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, 1_000
    drain(pid, [])
  end

  defp drain(pid, acc) do
    receive do
      {:trace, ^pid, :call, mfa} -> drain(pid, [mfa | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
