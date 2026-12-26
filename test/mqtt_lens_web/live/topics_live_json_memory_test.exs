defmodule MqttLensWeb.TopicsLiveJsonMemoryTest do
  @moduledoc """
  The JSON view of a payload with many nested levels does not stop the page
  `MqttLensWeb.TopicsLive` (ml-v86, criterion 4).

  Spec: features/web-security.md#rendering-untrusted-content-t5-t20 and
  architecture/resource-safety.md, "Process limits (T6, T8)".

  ## Contract

    * The page shows the first 65 536 bytes of the pretty form in `#detail-payload` and the
      cut notice in `#detail-truncated`.
    * The process of the page stays the same one. Its heap limit does not change.

  Not async: the tests replace the registered processes `MqttLens.Auth.Sessions` and
  `MqttLens.Store`.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLensWeb.StoreFixtures
  import Phoenix.LiveViewTest

  @moduletag :capture_log

  @max 65_536
  @heap_bytes 64 * 1_048_576

  setup do
    # A page that stops must fail the test with a message, not stop the test process.
    Process.flag(:trap_exit, true)
    start_test_sessions()
    start_test_store()
    :ok
  end

  # --- helpers ----------------------------------------------------------------------------

  # 63 arrays around as many copies of `unit` as fit in a payload of @max bytes.
  defp nested(unit) do
    count = div(@max - 2 * 63 + 1, byte_size(unit) + 1)
    items = Enum.map_join(1..count, ",", fn _ -> unit end)
    String.duplicate("[", 63) <> items <> String.duplicate("]", 63)
  end

  # The first @max bytes of the pretty form of nested(unit).
  defp expected(unit) do
    open = Enum.map_join(0..62, &(String.duplicate("  ", &1) <> "[\n"))
    line = String.duplicate("  ", 63) <> unit <> ",\n"
    binary_part(open <> String.duplicate(line, div(@max, byte_size(line)) + 1), 0, @max)
  end

  defp open_page do
    token = create_session!(%{scope: scope(["#"])})
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    view
  end

  # The HTML after `action`, or a failure if the page stops.
  defp run(view, action) do
    monitor = Process.monitor(view.pid)

    html =
      try do
        action.()
      catch
        :exit, _reason -> flunk("the page stopped: #{inspect(down_reason(monitor))}")
      end

    refute_received {:DOWN, ^monitor, :process, _pid, _reason}
    Process.demonitor(monitor, [:flush])
    html
  end

  defp down_reason(monitor) do
    receive do
      {:DOWN, ^monitor, :process, _pid, reason} -> reason
    after
      1_000 -> :unknown
    end
  end

  defp click(view, event, params), do: run(view, fn -> render_click(view, event, params) end)

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp assert_cut_json(html, payload, unit) do
    assert Enum.empty?(query(html, "#detail-view-error"))

    notice = html |> query("#topic-detail #detail-truncated") |> LazyHTML.text()
    assert notice =~ "The payload is cut. Original size: #{byte_size(payload)} bytes."

    # No assert with ==, because its message would show the whole text.
    data = html |> query("#detail-payload") |> LazyHTML.text()
    assert data === expected(unit), "the shown text is different (#{byte_size(data)} bytes)"
  end

  # --- tests ------------------------------------------------------------------------------

  for unit <- ["1", "[]", "{}"] do
    test "criterion 4: the JSON view of 63 arrays around #{unit} shows with the cut notice" do
      unit = unquote(unit)
      payload = nested(unit)
      put_message!("t/a", payload)
      view = open_page()

      click(view, "select_topic", %{"topic" => "t/a"})
      html = click(view, "set_view", %{"view" => "json"})
      assert_cut_json(html, payload, unit)

      # The page keeps its state and still works.
      html = click(view, "set_view", %{"view" => "text"})
      assert html |> query("#detail-payload") |> LazyHTML.text() === payload
      assert Enum.empty?(query(html, "#detail-truncated"))
    end
  end

  test "criterion 4: such messages for a page that is in the JSON view" do
    put_message!("t/a", "{}")
    view = open_page()
    click(view, "select_topic", %{"topic" => "t/a"})
    click(view, "set_view", %{"view" => "json"})

    for unit <- ["1", "[]", "1"] do
      payload = nested(unit)
      seq = put_message!("t/a", payload).seq
      batch = {:mqtt_lens, :batch, [{"t/a", seq}]}
      :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", batch)

      assert_cut_json(run(view, fn -> render(view) end), payload, unit)
    end
  end

  test "criterion 4: the heap limit of the page stays 64 MiB (control)" do
    view = open_page()
    assert {:max_heap_size, limit} = Process.info(view.pid, :max_heap_size)
    assert limit.size * :erlang.system_info(:wordsize) == @heap_bytes
    assert limit.kill
    assert limit.include_shared_binaries
  end
end
