defmodule MqttLensWeb.TopicsLive do
  @moduledoc """
  The "/" page: the topic tree, the detail of the selected topic, the view filter and the
  list of the new messages.

  All access checks run here, on the server (features/authorization.md):

    * `scope` comes from `MqttLensWeb.Auth` and never changes. `view_scope` is `scope`,
      narrowed with the view filter. The tree and the detail use only `view_scope`.
    * Each event goes through `MqttLensWeb.LiveEvents.check/3` first.
    * The Store is read for a topic (entry and message count) only after `Authz.visible?/2`. This is also true for
      each item of a Dispatcher batch: the Dispatcher sends all topics to all subscribers.

  The assigns hold the children of the root and of the expanded nodes, never the full
  list of the topics. The tree comes from `MqttLensWeb.TopicTreeCache`, which shares one
  build between the pages with the same view. The selected topic is only in the socket state, so no topic name
  goes into a URL. The message list is a stream of at most 200 entries with no payload.

  ## Notices

  The page shows a notice when the app is not connected to the broker, when the broker refused
  the subscription or a part of it, and when the Store has the maximum number of topics. A
  notice has a fixed text with no value. A connected page gets the changes of `Broker.status/0`,
  and it also reads the states again in each `@notice_interval_ms`: a stopped `Broker` sends no
  message, and the Store sends none. No read waits for a process, and a change builds no tree.
  Pause has no effect on the notices.

  `Broker.partly_refused?/0` is read only when `Broker.status/0` is `:connected`, so the page
  shows one notice at most about the connection.

  ## Live updates

    * Only a connected page subscribes to the Dispatcher. It also gets a heap limit.
    * A batch adds its visible messages to the list and reloads the detail of the selected
      topic. The tree changes at most once in each `:tree_interval_ms` (default 1 000 ms).
      The intervals of all pages start at the same times, so that they share the build.
      A tick accepts a tree that was built after the last change that the page got.
      The static render accepts a tree that is at most one interval old.
    * A resync reloads the tree and the detail and makes the list empty. It comes from the
      Dispatcher, from `resume`, or from a mailbox overload. The page checks its mailbox at
      each batch and at each resync of the Dispatcher. On an overload, it drops the waiting
      batches and resyncs and does one resync.
    * A resync makes the view of the payload again only when the entry of the selected topic
      changed: a new message, or an evicted payload. It always reads the count of the messages,
      because the count is not a part of the entry.
    * While paused, the page takes and drops the batches.
    * The list is held while the user reads it (`hold`). No batch and no resync changes a
      held list. The detail, the tree and the notices stay live. The page keeps no message
      for the list: it only records that it missed a change. `release` then makes the list
      empty, else it keeps the list. Pause is stronger: it ends the hold, and a paused page
      ignores `hold`.
    * A new view filter makes the list empty, so that no hidden topic stays on the page. It
      also ends the hold.
    * The list can be minimized (`collapse_list`). Then it is not on the page: a batch and a
      resync read no history for it and send no entry to the browser, and `hold` has no
      effect. The detail, the tree and the notices stay live. `collapse_list` ends the hold
      and makes the list empty. `expand_list` shows an empty list, which gets only the
      messages that come after it. Both events have no effect when the list is already in
      that state. Pause and minimize are independent.
    * The topics that get messages can be highlighted in the tree (`highlight_on`,
      `highlight_off`, off by default). While on, each batch adds the row of each visible
      topic (`TopicTree.row/2`) to a waiting set of at most 500 rows. Only topics that
      passed `Authz.visible?/2` on `view_scope` count. The tree tick sends the set as one
      `highlight` event, after the tree build, and empties it. `pause`, `set_filter`,
      `highlight_off` and the open or close of a node empty it too, so that no hidden topic
      and no wrong row lights up. A resync has no list of topics, so it adds no row. The
      highlight reads nothing from the Store.
    * Server messages do not touch the session, so they do not stop the idle timeout.

  A second `expand_node` of an expanded node closes it, and the nodes below it. Expanded
  nodes stay expanded after `set_filter`. A new filter that hides the selected topic
  gives the "not found" detail.

  The logout form is a normal HTTP form, not a LiveView event: only an HTTP
  response can clear the session cookie.
  """
  use MqttLensWeb, :live_view

  import MqttLensWeb.TopicComponents

  alias MqttLens.Authz
  alias MqttLens.Broker
  alias MqttLens.Config.Limits
  alias MqttLens.Dispatcher
  alias MqttLens.Display
  alias MqttLens.Store
  alias MqttLensWeb.LiveEvents
  alias MqttLensWeb.TopicTree
  alias MqttLensWeb.TopicTreeCache

  @max_expanded 50
  @max_messages 200
  @max_highlighted 500
  @tree_interval_ms 1_000
  @notice_interval_ms 2_000
  # architecture/resource-safety.md, "Process limits (T6, T8)".
  @max_heap_bytes 64 * 1024 * 1024
  # The display limit of one view (features/web-security.md, "cut rule").
  @max_view_bytes 65_536

  @impl true
  # Over a socket limit: no subscription and no Store read, but the same heap limit.
  # Only a connected socket has this assign.
  def mount(_params, _session, %{assigns: %{limit_reached: true}} = socket) do
    limit_heap()
    {:ok, socket}
  end

  def mount(_params, _session, socket) do
    # Before the first Store read, so that no change is lost between the two.
    if connected?(socket), do: start_live_updates()

    socket =
      socket
      |> assign(view_scope: socket.assigns.scope, filter: "", filter_error: false)
      |> assign(expanded: MapSet.new(), selected: nil, count: 0, detail: nil, view: "text")
      |> assign(paused: false, list_open: true, held: false, missed: false)
      |> assign(tree_timer: nil, tree_changed_at: nil)
      |> assign(highlight: false, highlight_rows: MapSet.new())
      |> stream(:messages, [], limit: @max_messages)
      |> assign_notices()

    max_age = if connected?(socket), do: 0, else: tree_interval_ms()
    socket = build_tree(socket, max_age)

    {:ok, socket}
  end

  # Query parameters have no effect.
  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_event(event, params, socket) do
    case LiveEvents.check(event, params, socket.assigns.current_user.sub) do
      {:ok, key, values} -> {:noreply, run(key, values, socket)}
      {:error, _reason} -> {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:mqtt_lens, _kind, _items}, %{assigns: %{paused: true}} = socket),
    do: {:noreply, socket}

  def handle_info({:mqtt_lens, :batch, items}, socket),
    do: {:noreply, unless_overloaded(socket, &apply_batch(&1, items))}

  def handle_info({:mqtt_lens, :resync}, %{assigns: %{paused: true}} = socket),
    do: {:noreply, socket}

  def handle_info({:mqtt_lens, :resync}, socket),
    do: {:noreply, unless_overloaded(socket, &resync/1)}

  # A tree that was built after the last change that this page got is new enough.
  def handle_info(:tree_tick, socket) do
    max_age = age_ms(socket.assigns.tree_changed_at)
    {:noreply, socket |> assign(tree_timer: nil) |> build_tree(max_age) |> send_highlight()}
  end

  def handle_info({:broker_status, _status}, socket), do: {:noreply, assign_notices(socket)}

  def handle_info(:notice_tick, socket) do
    schedule_notice_tick()
    {:noreply, assign_notices(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp limit_heap do
    Process.flag(:max_heap_size, %{
      size: div(@max_heap_bytes, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: true,
      # The frames of waiting events are binaries outside the heap.
      include_shared_binaries: true
    })
  end

  defp start_live_updates do
    limit_heap()
    :ok = Dispatcher.subscribe()
    :ok = Broker.subscribe_status()
    schedule_notice_tick()
  end

  # --- notices ----------------------------------------------------------------

  defp schedule_notice_tick, do: Process.send_after(self(), :notice_tick, @notice_interval_ms)

  defp assign_notices(socket),
    do: assign(socket, notices: connection_notices(Broker.status()) ++ limit_notices())

  defp connection_notices(:connected) do
    text = "The MQTT broker refused a part of the subscription. Some topics do not come in."
    if Broker.partly_refused?(), do: [{"partly-refused", text}], else: []
  end

  defp connection_notices(:refused),
    do: [{"refused", "The MQTT broker refused the subscription. No topics come in."}]

  defp connection_notices(:not_connected) do
    text = "The app is not connected to the MQTT broker. The data on this page can be old."
    [{"not-connected", text}]
  end

  defp limit_notices do
    limits = Application.get_env(:mqtt_lens, :limits) || Limits.load!(%{})

    if Store.stats().topics >= limits.max_topics,
      do: [{"topic-limit", "The topic limit is reached. New topics do not show."}],
      else: []
  end

  # --- live updates -----------------------------------------------------------

  # A slow page drops the waiting messages of the Dispatcher and does one resync for them.
  defp unless_overloaded(socket, handle) do
    if Dispatcher.overloaded?() do
      Dispatcher.drain()
      resync(socket)
    else
      handle.(socket)
    end
  end

  # The check comes first: a hidden item causes no Store read and no change.
  defp apply_batch(socket, items) do
    scope = socket.assigns.view_scope

    case Enum.filter(items, fn {topic, _seq} -> Authz.visible?(scope, topic) end) do
      [] ->
        socket

      visible ->
        socket
        |> add_to_list(visible)
        |> update_detail(visible)
        |> add_highlight(visible)
        |> mark_tree()
    end
  end

  defp add_to_list(%{assigns: %{list_open: false}} = socket, _items), do: socket
  defp add_to_list(%{assigns: %{held: true}} = socket, _items), do: assign(socket, missed: true)
  defp add_to_list(socket, items), do: add_messages(socket, items)

  # `items` is visible and oldest first. Each item gives the entry of its own seq.
  defp add_messages(socket, items) do
    items = Enum.take(items, -@max_messages)
    messages = read_messages(items)

    Enum.reduce(items, socket, fn {_topic, seq}, socket ->
      case messages do
        %{^seq => message} ->
          stream_insert(socket, :messages, message, at: 0, limit: @max_messages)

        # The entry is not in the Store any more.
        _gone ->
          socket
      end
    end)
  end

  # seq => list entry, with no payload. One read for each topic.
  defp read_messages(items) do
    seqs = MapSet.new(items, fn {_topic, seq} -> seq end)

    for topic <- items |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        entry <- Store.history(topic),
        MapSet.member?(seqs, entry.seq),
        into: %{} do
      message =
        entry
        |> Map.take([:topic, :size, :qos, :retain])
        |> Map.merge(%{id: entry.seq, received_at: received_at(entry)})

      {entry.seq, message}
    end
  end

  defp update_detail(%{assigns: %{selected: %Store.Entry{topic: topic}}} = socket, items) do
    if List.keymember?(items, topic, 0), do: load_topic(socket, topic), else: socket
  end

  defp update_detail(socket, _items), do: socket

  defp resync(socket) do
    socket
    |> reset_list()
    |> refresh_detail()
    |> mark_tree()
  end

  # Resyncs can come many times each second (T8), so the view of an entry that the page
  # already shows is not made again. The full entry is compared: an eviction keeps the seq.
  # The count is read each time: the Store writes it after the entry.
  defp refresh_detail(%{assigns: %{selected: %Store.Entry{topic: topic} = shown}} = socket) do
    case read_entry(socket, topic) do
      ^shown ->
        count = Store.count(topic)
        assign(socket, count: count, detail: %{socket.assigns.detail | count: count})

      entry ->
        show_entry(socket, entry)
    end
  end

  defp refresh_detail(socket), do: socket

  defp reset_list(%{assigns: %{list_open: false}} = socket), do: socket
  defp reset_list(%{assigns: %{held: true}} = socket), do: assign(socket, missed: true)
  defp reset_list(socket), do: stream(socket, :messages, [], reset: true)

  defp end_hold(socket), do: assign(socket, held: false, missed: false)

  # The tree is built at the end of the interval, one time for all changes in it.
  defp mark_tree(socket) do
    socket = assign(socket, tree_changed_at: System.monotonic_time())

    if socket.assigns.tree_timer do
      socket
    else
      # The next multiple of the interval, so that all pages ask for the tree together.
      interval = tree_interval_ms()
      delay = interval - Integer.mod(System.monotonic_time(:millisecond), interval)

      assign(socket, tree_timer: Process.send_after(self(), :tree_tick, delay))
    end
  end

  # The full milliseconds since a native monotonic time. 0 with no time.
  defp age_ms(nil), do: 0

  defp age_ms(time),
    do: System.convert_time_unit(System.monotonic_time() - time, :native, :millisecond)

  defp tree_interval_ms do
    :mqtt_lens
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:tree_interval_ms, @tree_interval_ms)
  end

  # --- highlight --------------------------------------------------------------

  # `items` is visible. The set stops at its maximum size.
  defp add_highlight(%{assigns: %{highlight: false}} = socket, _items), do: socket

  defp add_highlight(socket, items) do
    %{expanded: expanded, highlight_rows: rows} = socket.assigns

    rows =
      Enum.reduce_while(items, rows, fn {topic, _seq}, rows ->
        if MapSet.size(rows) < @max_highlighted,
          # A copy, so that a kept row does not keep the whole topic name in memory.
          do: {:cont, MapSet.put(rows, :binary.copy(TopicTree.row(topic, expanded)))},
          else: {:halt, rows}
      end)

    assign(socket, highlight_rows: rows)
  end

  # After the tree build, so that the row of a new topic is on the page.
  defp send_highlight(socket) do
    case Enum.map(socket.assigns.highlight_rows, &TopicTree.to_attribute/1) do
      [] -> socket
      nodes -> socket |> drop_highlight() |> push_event("highlight", %{nodes: nodes})
    end
  end

  defp drop_highlight(socket), do: assign(socket, highlight_rows: MapSet.new())

  # --- events -----------------------------------------------------------------

  defp run(:expand_node, %{"node" => value}, socket) do
    %{expanded: expanded, tree: tree} = socket.assigns
    node = TopicTree.from_attribute(value)

    cond do
      MapSet.member?(expanded, node) ->
        socket |> assign(expanded: close(expanded, node)) |> drop_highlight() |> build_tree()

      MapSet.size(expanded) < @max_expanded and can_expand?(tree, node) ->
        socket
        |> assign(expanded: MapSet.put(expanded, node))
        |> drop_highlight()
        |> build_tree()

      true ->
        socket
    end
  end

  defp run(:select_topic, %{"topic" => value}, socket),
    do: load_topic(socket, TopicTree.from_attribute(value))

  defp run(:set_view, %{"view" => view}, socket),
    do: socket |> assign(view: view) |> build_detail()

  defp run(:set_filter, %{"filter" => filter}, socket) do
    case view_scope(socket.assigns.scope, filter) do
      {:ok, view_scope} ->
        socket
        |> assign(view_scope: view_scope, filter: filter, filter_error: false)
        |> end_hold()
        |> drop_highlight()
        |> stream(:messages, [], reset: true)
        |> build_tree()
        |> check_selected()

      {:error, _reason} ->
        assign(socket, filter: filter, filter_error: true)
    end
  end

  defp run(:pause, _values, socket),
    do: socket |> end_hold() |> drop_highlight() |> assign(paused: true)

  defp run(:resume, _values, socket),
    do: socket |> assign(paused: false) |> end_hold() |> resync()

  defp run(:hold, _values, %{assigns: %{paused: false, list_open: true}} = socket),
    do: assign(socket, held: true)

  defp run(:hold, _values, socket), do: socket

  # After a missed change the list is not complete, so it starts again, as after `resume`.
  defp run(:release, _values, %{assigns: %{held: true, missed: true}} = socket),
    do: socket |> end_hold() |> reset_list()

  defp run(:release, _values, socket), do: end_hold(socket)

  defp run(:collapse_list, _values, %{assigns: %{list_open: true}} = socket) do
    socket
    |> end_hold()
    |> assign(list_open: false)
    |> stream(:messages, [], reset: true)
  end

  defp run(:collapse_list, _values, socket), do: socket

  # The stream is already empty, and a minimized page adds nothing to it.
  defp run(:expand_list, _values, socket), do: assign(socket, list_open: true)

  # A second `highlight_on` keeps the waiting rows.
  defp run(:highlight_on, _values, socket), do: assign(socket, highlight: true)

  defp run(:highlight_off, _values, socket),
    do: socket |> assign(highlight: false) |> drop_highlight()

  # Each filter narrows the session scope again, so it replaces the old filter.
  defp view_scope(scope, ""), do: {:ok, scope}
  defp view_scope(scope, filter), do: Authz.narrow(scope, filter)

  defp check_selected(%{assigns: %{selected: %Store.Entry{topic: topic}}} = socket) do
    if Authz.visible?(socket.assigns.view_scope, topic),
      do: socket,
      else: assign(socket, selected: :not_found, detail: :not_found)
  end

  defp check_selected(socket), do: socket

  # --- tree -------------------------------------------------------------------

  defp build_tree(socket, max_age_ms \\ 0) do
    %{view_scope: scope, expanded: expanded} = socket.assigns
    assign(socket, tree: TopicTreeCache.fetch(scope, expanded, max_age_ms))
  end

  # Only a node that is in the tree and has children can be opened.
  defp can_expand?(%{nodes: nodes}, node) do
    Enum.any?(nodes, fn child ->
      (child.node == node and child.expandable?) or
        (child.branch != nil and can_expand?(child.branch, node))
    end)
  end

  defp close(expanded, node) do
    MapSet.reject(expanded, &(&1 == node or String.starts_with?(&1, node <> "/")))
  end

  # --- detail -----------------------------------------------------------------

  defp load_topic(socket, topic), do: show_entry(socket, read_entry(socket, topic))

  # nil for a hidden or missing topic.
  defp read_entry(socket, topic) do
    if Authz.visible?(socket.assigns.view_scope, topic), do: Store.last(topic)
  end

  defp show_entry(socket, %Store.Entry{topic: topic} = entry),
    do: socket |> assign(selected: entry, count: Store.count(topic)) |> build_detail()

  defp show_entry(socket, nil), do: assign(socket, selected: :not_found, detail: :not_found)

  defp build_detail(%{assigns: %{selected: %Store.Entry{} = entry}} = socket) do
    %{view: view, count: count} = socket.assigns
    assign(socket, detail: detail(entry, view, count))
  end

  defp build_detail(socket), do: socket

  defp detail(entry, view, count) do
    {data, view_error, view_cut, duplicate_keys} = payload_view(entry, view)

    %{
      topic: entry.topic,
      count: count,
      data: data,
      view_error: view_error,
      duplicate_keys: duplicate_keys,
      evicted: entry.payload == nil,
      cut: entry.truncated or view_cut or byte_size(entry.payload || "") > @max_view_bytes,
      size: entry.size,
      retain: entry.retain,
      qos: entry.qos,
      received_at: received_at(entry)
    }
  end

  defp received_at(entry), do: DateTime.from_unix!(entry.received_at, :millisecond)

  # {data of the view or nil, error text or nil, cut by the display limit,
  #  JSON view with a duplicate key}
  defp payload_view(%{payload: nil}, _view), do: {nil, nil, false, false}

  defp payload_view(%{payload: payload} = entry, view) do
    opts = [truncated: entry.truncated, size: entry.size]

    result =
      case view do
        "json" -> Display.json(payload, opts)
        "hex" -> Display.hex(payload, opts)
        "text" -> text_view(payload, opts)
      end

    case result do
      {:ok, shown} -> {shown.data, nil, shown.cut, Map.has_key?(shown, :duplicate_keys)}
      {:error, reason} -> {nil, error_text(reason), false, false}
    end
  end

  # A binary payload shows as hex only.
  defp text_view(payload, opts) do
    case Display.text(payload, opts) do
      {:error, :not_text} -> Display.hex(payload, opts)
      result -> result
    end
  end

  defp error_text(:invalid_json), do: "The payload is not valid JSON."
  defp error_text(:not_text), do: "The payload is not text."
  defp error_text(:too_large), do: "The payload is too large for the JSON view."
  defp error_text(:too_deep), do: "The JSON has too many levels for the JSON view."

  # --- render -----------------------------------------------------------------

  @impl true
  def render(%{limit_reached: true} = assigns) do
    ~H"""
    <p>Too many open tabs. Close a tab and reload.</p>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="topics-page">
      <header class="topics-header">
        <p>Signed in as {@current_user.name}</p>
        <.form for={%{}} action={~p"/auth/logout"} method="delete">
          <button type="submit" class="topics-button">Log out</button>
        </.form>
      </header>
      <div id="ingest-notices" class="ingest-notices" role="status">
        <p :for={{name, text} <- @notices} data-notice={name}>{text}</p>
      </div>
      <.filter_form filter={@filter} error={@filter_error} />
      <.pause_button paused={@paused} highlight={@highlight} />
      <div class="topics-columns">
        <.tree tree={@tree} expanded={@expanded} />
        <.detail detail={@detail} view={@view} />
      </div>
      <.message_list
        messages={@streams.messages}
        open={@list_open}
        held={@held}
        paused={@paused}
      />
    </div>
    """
  end
end
