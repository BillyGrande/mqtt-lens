defmodule MqttLensWeb.TopicsLiveJsonNoticeTest do
  @moduledoc """
  The notice about a duplicate key in the JSON view of `MqttLensWeb.TopicsLive`
  (ml-y05.35.2.4, criteria 2 and 3).

  Spec: features/web-security.md#rendering-untrusted-content-t5-t20.

  ## Contract

    * `p#detail-duplicate-keys` is in `#topic-detail`, with the class `detail-notice` and a
      fixed text. It has no part of the payload.
    * It is there only when the page shows the JSON view of a payload with a duplicate key.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  alias MqttLens.Store

  @moduletag :capture_log

  @notice "#topic-detail p#detail-duplicate-keys"
  @text "The JSON has a duplicate key. This view shows only one of its values. " <>
          "The text view shows all."
  @duplicate ~s({"setpoint":20,"setpoint":95})
  @unique ~s({"setpoint":20,"other":95})

  setup do
    start_test_sessions()
    :ok
  end

  # --- helpers ----------------------------------------------------------------------------

  # A page with the detail of `topic` in the JSON view.
  defp open_json(topic) do
    token = create_session!(%{scope: scope(["#"])})
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    select(view, topic)
    set_view(view, "json")
    view
  end

  defp open_payload(payload) do
    start_test_store()
    put_message!("t/a", payload)
    open_json("t/a")
  end

  defp select(view, topic), do: render_click(view, "select_topic", %{"topic" => topic})
  defp set_view(view, name), do: render_click(view, "set_view", %{"view" => name})

  defp broadcast(view, message) do
    :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  # Stores one message and sends its batch to the page.
  defp receive_message(view, topic, payload),
    do: broadcast(view, {:mqtt_lens, :batch, [{topic, put_message!(topic, payload).seq}]})

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  # The words of an element, with one space between them.
  defp text(html, selector) do
    found = html |> query(selector) |> Enum.map(&LazyHTML.text/1)
    assert length(found) == 1, "expected one #{selector}, found #{length(found)}"
    found |> hd() |> String.split() |> Enum.join(" ")
  end

  defp assert_notice(html), do: assert(text(html, @notice) == @text)

  # The id and the text: no form of the notice is there.
  defp refute_notice(html) do
    refute html =~ "detail-duplicate-keys"
    refute html =~ "duplicate key"
  end

  # --- tests ------------------------------------------------------------------------------

  describe "criterion 2: the notice" do
    test "shows in the JSON view, with the style of the other notices" do
      html = @duplicate |> open_payload() |> render()

      assert_notice(html)
      assert html |> query(@notice) |> LazyHTML.attribute("class") == ["detail-notice"]
      assert text(html, "#detail-payload") == ~s({ "setpoint": 20 })
      assert Enum.empty?(query(html, "#detail-view-error"))
      assert Enum.empty?(query(html, "#detail-truncated"))
    end

    test "shows for a duplicate at a lower level and for an escaped key" do
      for payload <- [~s([1,{"x":{"a":1,"a":2}}]), ~S({"a":1,"\u0061":2})] do
        start_test_store()
        put_message!("t/a", payload)
        assert_notice(render(open_json("t/a")))
        stop_supervised!(Store)
      end
    end

    test "does not show in the text view and the hex view" do
      view = open_payload(@duplicate)
      assert_notice(render(view))

      for name <- ["text", "hex"] do
        refute_notice(set_view(view, name))
        assert_notice(set_view(view, "json"))
      end
    end

    test "does not show for JSON with no duplicate (control)" do
      for payload <- [@unique, ~s([{"a":1},{"a":{"a":2}}]), "[]", "1"] do
        start_test_store()
        put_message!("t/a", payload)
        html = render(open_json("t/a"))
        refute_notice(html)
        refute Enum.empty?(query(html, "#detail-payload"))
        stop_supervised!(Store)
      end
    end

    test "does not show with an error of the JSON view (control)" do
      html = ~s({"a":1,"a":2) |> open_payload() |> render()
      refute_notice(html)
      assert text(html, "#detail-view-error") == "The payload is not valid JSON."
    end

    test "has no part of the payload" do
      payload = ~s({"<b>key-mark</b>":"first-mark","<b>key-mark</b>":"second-mark"})
      html = payload |> open_payload() |> render()

      assert_notice(html)
      notice = html |> query(@notice) |> LazyHTML.to_html()
      refute notice =~ "mark"
      assert Enum.empty?(query(html, @notice <> " *"))
      # The value that the view does not show is in no other place of the page.
      refute html =~ "second-mark"
    end

    test "shows together with the notice of a cut view" do
      payload = ~s({"a":[#{Enum.map_join(1..20_000, ",", fn _ -> "1" end)}],"b":1,"b":2})
      html = payload |> open_payload() |> render()

      assert_notice(html)
      assert text(html, "#detail-truncated") =~ "The payload is cut."
    end
  end

  describe "criterion 2: the notice follows the payload" do
    test "a new message of the topic adds and removes it" do
      view = open_payload(@unique)
      refute_notice(render(view))

      assert_notice(receive_message(view, "t/a", @duplicate))
      refute_notice(receive_message(view, "t/a", @unique))
    end

    test "a resync with the same message keeps it" do
      view = open_payload(@duplicate)
      assert_notice(broadcast(view, {:mqtt_lens, :resync}))
    end

    test "the selection of a different topic removes it" do
      view = open_payload(@duplicate)
      put_message!("t/b", @unique)

      assert_notice(render(view))
      refute_notice(select(view, "t/b"))
      assert_notice(select(view, "t/a"))
      refute_notice(select(view, "t/missing"))
    end

    test "an evicted payload has none" do
      start_test_store(small_store_opts())
      put_message!("t/a", @duplicate)
      view = open_json("t/a")
      assert_notice(render(view))

      fill_until_evicted!("t/a", "big")
      html = select(view, "t/a")
      refute_notice(html)
      refute Enum.empty?(query(html, "#detail-evicted"))
    end
  end

  test "criterion 3: the JSON view shows the numbers of the source" do
    html = ~s([1e-999,1.0,1E5,-0,0.10,1e400]) |> open_payload() |> render()

    assert text(html, "#detail-payload") == "[ 1e-999, 1.0, 1E5, -0, 0.10, 1e400 ]"
    assert Enum.empty?(query(html, "#detail-view-error"))
    refute_notice(html)
  end
end
