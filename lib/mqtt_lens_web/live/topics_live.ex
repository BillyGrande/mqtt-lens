defmodule MqttLensWeb.TopicsLive do
  @moduledoc """
  The "/" page: the topic tree, the detail of the selected topic and the view filter.

  All access checks run here, on the server (features/authorization.md):

    * `scope` comes from `MqttLensWeb.Auth` and never changes. `view_scope` is `scope`,
      narrowed with the view filter. The tree and the detail use only `view_scope`.
    * Each event goes through `MqttLensWeb.LiveEvents.check/3` first.
    * The Store is read for a topic only after `Authz.visible?/2`.

  The assigns hold the children of the root and of the expanded nodes, never the full
  list of the topics. The selected topic is only in the socket state, so no topic name
  goes into a URL. There are no live updates: the tree and the detail are a snapshot.

  A second `expand_node` of an expanded node closes it, and the nodes below it. Expanded
  nodes stay expanded after `set_filter`. A new filter that hides the selected topic
  gives the "not found" detail.

  The logout form is a normal HTTP form, not a LiveView event: only an HTTP
  response can clear the session cookie.
  """
  use MqttLensWeb, :live_view

  import MqttLensWeb.TopicComponents

  alias MqttLens.Authz
  alias MqttLens.Display
  alias MqttLens.Store
  alias MqttLensWeb.LiveEvents
  alias MqttLensWeb.TopicTree

  @max_children 500
  @max_expanded 50
  # The display limit of one view (features/web-security.md, "cut rule").
  @max_view_bytes 65_536

  @impl true
  # Over the socket limit: no Store read.
  def mount(_params, _session, %{assigns: %{limit_reached: true}} = socket), do: {:ok, socket}

  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(view_scope: socket.assigns.scope, filter: "", filter_error: false)
      |> assign(expanded: MapSet.new(), selected: nil, detail: nil, view: "text")
      |> build_tree()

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

  defp run(:expand_node, %{"node" => node}, socket) do
    %{expanded: expanded, tree: tree} = socket.assigns

    cond do
      MapSet.member?(expanded, node) ->
        socket |> assign(expanded: close(expanded, node)) |> build_tree()

      MapSet.size(expanded) < @max_expanded and can_expand?(tree, node) ->
        socket |> assign(expanded: MapSet.put(expanded, node)) |> build_tree()

      true ->
        socket
    end
  end

  defp run(:select_topic, %{"topic" => topic}, socket) do
    with true <- Authz.visible?(socket.assigns.view_scope, topic),
         %Store.Entry{} = entry <- Store.last(topic) do
      socket |> assign(selected: entry) |> build_detail()
    else
      _hidden_or_missing -> assign(socket, selected: :not_found, detail: :not_found)
    end
  end

  defp run(:set_view, %{"view" => view}, socket),
    do: socket |> assign(view: view) |> build_detail()

  defp run(:set_filter, %{"filter" => filter}, socket) do
    case view_scope(socket.assigns.scope, filter) do
      {:ok, view_scope} ->
        socket
        |> assign(view_scope: view_scope, filter: filter, filter_error: false)
        |> build_tree()
        |> check_selected()

      {:error, _reason} ->
        assign(socket, filter: filter, filter_error: true)
    end
  end

  # Live updates are not part of this page yet.
  defp run(key, _values, socket) when key in [:pause, :resume], do: socket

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

  defp build_tree(socket) do
    %{view_scope: scope, expanded: expanded} = socket.assigns
    assign(socket, tree: branch(Store.topics(), scope, expanded, nil))
  end

  defp branch(topics, scope, expanded, prefix) do
    {shown, rest} = topics |> TopicTree.children(scope, prefix) |> Enum.split(@max_children)

    nodes =
      Enum.map(shown, fn child ->
        expandable? = child.count > 1 or not child.topic?

        below =
          if expandable? and MapSet.member?(expanded, child.node),
            do: branch(topics, scope, expanded, child.node)

        Map.merge(child, %{expandable?: expandable?, branch: below})
      end)

    %{nodes: nodes, more: length(rest)}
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

  defp build_detail(%{assigns: %{selected: %Store.Entry{} = entry, view: view}} = socket),
    do: assign(socket, detail: detail(entry, view))

  defp build_detail(socket), do: socket

  defp detail(entry, view) do
    {data, view_error, view_cut} = payload_view(entry, view)

    %{
      topic: entry.topic,
      data: data,
      view_error: view_error,
      evicted: entry.payload == nil,
      cut: entry.truncated or view_cut or byte_size(entry.payload || "") > @max_view_bytes,
      size: entry.size,
      retain: entry.retain,
      qos: entry.qos,
      received_at: DateTime.from_unix!(entry.received_at, :millisecond)
    }
  end

  # {data of the view or nil, error text or nil, cut by the display limit}
  defp payload_view(%{payload: nil}, _view), do: {nil, nil, false}

  defp payload_view(%{payload: payload} = entry, view) do
    opts = [truncated: entry.truncated, size: entry.size]

    result =
      case view do
        "json" -> Display.json(payload, opts)
        "hex" -> Display.hex(payload, opts)
        "text" -> text_view(payload, opts)
      end

    case result do
      {:ok, shown} -> {shown.data, nil, shown.cut}
      {:error, reason} -> {nil, error_text(reason), false}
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
      <.filter_form filter={@filter} error={@filter_error} />
      <div class="topics-columns">
        <.tree tree={@tree} expanded={@expanded} />
        <.detail detail={@detail} view={@view} />
      </div>
    </div>
    """
  end
end
