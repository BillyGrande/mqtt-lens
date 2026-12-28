defmodule MqttLensWeb.TopicComponents do
  @moduledoc """
  The elements of `MqttLensWeb.TopicsLive`: the filter form, the pause button and the
  highlight button, the topic tree, the topic detail and the message list. The button of the message list sends
  `collapse_list` or `expand_list`, which minimize it and show it again.

  Topic names and levels are shown through `MqttLens.Display.sanitize/1`, and HEEx
  escapes all text. The path is only in the attributes that send it back to the server,
  in the form of `MqttLensWeb.TopicTree.to_attribute/1`.
  """
  use Phoenix.Component

  alias MqttLens.Display
  alias MqttLensWeb.TopicTree
  alias Phoenix.LiveView.JS

  attr :filter, :string, required: true
  attr :error, :boolean, required: true

  def filter_form(assigns) do
    ~H"""
    <form id="filter-form" class="topics-filter" phx-submit="set_filter">
      <input
        type="text"
        name="filter"
        value={@filter}
        maxlength="1024"
        autocomplete="off"
        spellcheck="false"
        aria-label="View filter"
        placeholder="View filter, for example telemetry/+/temp"
      />
      <button type="submit" class="topics-button">Apply</button>
    </form>
    <p :if={@error} id="filter-error" class="topics-error">
      This is not a valid topic filter. The view did not change.
    </p>
    """
  end

  attr :paused, :boolean, required: true
  attr :highlight, :boolean, required: true

  # The highlight button is one element in both states, so it keeps the focus. Its text
  # gives the state.
  def pause_button(assigns) do
    ~H"""
    <div class="detail-views">
      <button :if={!@paused} type="button" class="topics-button" phx-click="pause">Pause</button>
      <button :if={@paused} type="button" class="topics-button" phx-click="resume">Resume</button>
      <button
        id="highlight-button"
        type="button"
        class="topics-button"
        phx-click={if @highlight, do: "highlight_off", else: "highlight_on"}
      >
        {if @highlight, do: "Stop highlight", else: "Highlight updates"}
      </button>
      <span :if={@paused} class="topics-muted">The message list and the detail are paused.</span>
    </div>
    """
  end

  attr :messages, :any, required: true, doc: "the stream of the list entries"
  attr :open, :boolean, default: true, doc: "false: the list is minimized"
  attr :held, :boolean, default: false
  attr :paused, :boolean, default: false

  # The list is its own scroll area with a fixed height, so it does not change the length of
  # the page. app.js reads `data-state` and runs `data-hold` after a scroll down. The row of
  # the hold has a fixed height too: its text does not move the list.
  #
  # A minimized list has only its title and its button. The button is one element in both
  # states, so it keeps the focus. Its text gives the state.
  def message_list(assigns) do
    ~H"""
    <section class="topic-detail">
      <div class="list-title">
        <h2 id="message-list-title">New messages</h2>
        <button
          type="button"
          class="topics-button"
          phx-click={if @open, do: "collapse_list", else: "expand_list"}
        >
          {if @open, do: "Minimize", else: "Show"}
        </button>
      </div>
      <div :if={@open} class="list-hold" role="status">
        <span :if={@held} data-list-hold>The message list waits while you read.</span>
        <button :if={@held} type="button" class="topics-button" phx-click="release">
          Show new messages
        </button>
      </div>
      <ol
        :if={@open}
        id="message-list"
        phx-update="stream"
        data-state={list_state(@held, @paused)}
        data-hold={JS.push("hold")}
        tabindex="0"
        aria-labelledby="message-list-title"
      >
        <li :for={{dom_id, message} <- @messages} id={dom_id} class="detail-meta" data-message>
          <time
            data-message-received-at
            datetime={DateTime.to_iso8601(message.received_at)}
          >
            {Calendar.strftime(message.received_at, "%H:%M:%S UTC")}
          </time>
          <button
            type="button"
            class="tree-topic text-left break-all"
            phx-click="select_topic"
            phx-value-topic={TopicTree.to_attribute(message.topic)}
          >
            <span data-message-topic>{Display.sanitize(message.topic)}</span>
          </button>
          <span data-message-size>{message.size} bytes</span>
          <span data-message-qos>QoS {message.qos}</span>
          <span data-message-retain={to_string(message.retain)}>
            {if message.retain, do: "Retained", else: "Not retained"}
          </span>
        </li>
      </ol>
    </section>
    """
  end

  defp list_state(_held, true = _paused), do: "paused"
  defp list_state(true, false), do: "held"
  defp list_state(false, false), do: "live"

  attr :tree, :map, required: true
  attr :expanded, :any, required: true

  def tree(assigns) do
    ~H"""
    <nav id="topic-tree" class="topic-tree" aria-label="Topics">
      <p :if={@tree.nodes == []} class="topics-muted">No topics.</p>
      <.branch branch={@tree} expanded={@expanded} />
    </nav>
    """
  end

  attr :branch, :map, required: true
  attr :expanded, :any, required: true

  defp branch(assigns) do
    ~H"""
    <ul>
      <li :for={node <- @branch.nodes} data-tree-node={TopicTree.to_attribute(node.node)}>
        <div class="tree-row">
          <button
            :if={node.expandable?}
            type="button"
            class="tree-toggle"
            phx-click="expand_node"
            phx-value-node={TopicTree.to_attribute(node.node)}
            aria-expanded={to_string(MapSet.member?(@expanded, node.node))}
            aria-label="Open or close"
          >
            {if node.branch, do: "-", else: "+"}
          </button>
          <span :if={!node.expandable?} class="tree-toggle"></span>
          <button
            :if={node.topic?}
            type="button"
            class="tree-topic"
            phx-click="select_topic"
            phx-value-topic={TopicTree.to_attribute(node.node)}
          >
            <.level level={node.level} />
          </button>
          <span :if={!node.topic?}><.level level={node.level} /></span>
          <span class="tree-count" data-tree-count>{node.count}</span>
        </div>
        <.branch :if={node.branch} branch={node.branch} expanded={@expanded} />
      </li>
    </ul>
    <p :if={@branch.more > 0} class="topics-muted" data-tree-more>{@branch.more} more</p>
    """
  end

  attr :level, :string, required: true

  # An empty level has no text, so it gets a mark that is not part of the name.
  defp level(assigns) do
    ~H"""
    <span data-tree-level>{Display.sanitize(@level)}</span><span
      :if={@level == ""}
      class="topics-muted"
    >(empty)</span>
    """
  end

  attr :detail, :any, required: true, doc: "nil, :not_found or the map of the topic"
  attr :view, :string, required: true

  def detail(%{detail: nil} = assigns) do
    ~H"""
    <section id="topic-detail" class="topic-detail" tabindex="0" aria-label="Topic detail">
      <p class="topics-muted">Select a topic.</p>
    </section>
    """
  end

  def detail(%{detail: :not_found} = assigns) do
    ~H"""
    <section id="topic-detail" class="topic-detail" tabindex="0" aria-label="Topic detail">
      <p id="topic-not-found">Topic not found.</p>
    </section>
    """
  end

  def detail(assigns) do
    ~H"""
    <section id="topic-detail" class="topic-detail" tabindex="0" aria-label="Topic detail">
      <h2 id="detail-topic">{Display.sanitize(@detail.topic)}</h2>
      <div class="detail-meta">
        <span id="detail-count">Messages received: {@detail.count}</span>
        <span id="detail-size">{@detail.size} bytes</span>
        <span id="detail-qos">QoS {@detail.qos}</span>
        <span id="detail-retain" data-retain={to_string(@detail.retain)}>
          {if @detail.retain, do: "Retained", else: "Not retained"}
        </span>
        <time id="detail-received-at" datetime={DateTime.to_iso8601(@detail.received_at)}>
          {Calendar.strftime(@detail.received_at, "%Y-%m-%d %H:%M:%S UTC")}
        </time>
      </div>
      <div class="detail-views">
        <button
          :for={{name, label} <- [{"text", "Text"}, {"json", "JSON"}, {"hex", "Hex"}]}
          type="button"
          class="topics-button"
          phx-click="set_view"
          phx-value-view={name}
          aria-pressed={to_string(@view == name)}
        >
          {label}
        </button>
      </div>
      <p :if={@detail.cut} id="detail-truncated" class="detail-notice">
        The payload is cut. Original size: {@detail.size} bytes.
      </p>
      <p :if={@detail.evicted} id="detail-evicted" class="detail-notice">
        The payload is no longer in memory.
      </p>
      <p :if={@detail.duplicate_keys} id="detail-duplicate-keys" class="detail-notice">
        The JSON has a duplicate key. This view shows only one of its values. The text view shows all.
      </p>
      <p :if={@detail.view_error} id="detail-view-error" class="topics-error">
        {@detail.view_error}
      </p>
      <%!-- The parser drops one LF after <pre>, so a LF of the payload is kept. --%>
      <pre :if={@detail.data} id="detail-payload">{"\n" <> @detail.data}</pre>
    </section>
    """
  end
end
