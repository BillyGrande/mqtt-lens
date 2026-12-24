defmodule MqttLensWeb.EntryComponents do
  @moduledoc """
  The one layout of the pages before the login: `/login`, `/auth/logged-out`
  and the 403 page of the login.

  The drawing is decoration. It is the same for each request and has only
  neutral example topics. It takes no value from the request or the session.
  """
  use Phoenix.Component

  # {topic, value} of each row of the drawing.
  @rows [
    {"site/hall-1/temperature", "21.4"},
    {"site/hall-1/humidity", "48"},
    {"site/hall-1/door", "closed"},
    {"site/hall-2/temperature", "19.8"},
    {"site/hall-2/fan/speed", "1250"},
    {"site/hall-2/fan/state", "idle"},
    {"lab/bench-3/voltage", "3.31"},
    {"lab/bench-3/current", "0.42"},
    {"lab/oven/temperature", "182.0"},
    {"lab/oven/state", "on"},
    {"plant/pump-7/pressure", "2.6"},
    {"plant/pump-7/flow", "14.9"},
    {"plant/tank/level", "73"},
    {"plant/tank/valve", "open"},
    {"office/meter/power", "412"},
    {"office/meter/energy", "9031"}
  ]

  @doc "The page: a panel with the text and the one action, then the drawing."
  slot :inner_block, required: true

  def entry_page(assigns) do
    ~H"""
    <main class="entry-page">
      <div class="entry-panel">
        <div class="entry-content">
          {render_slot(@inner_block)}
        </div>
      </div>
      <.drawing />
    </main>
    """
  end

  @doc "Example topics, and a lens that makes some of them clear."
  def drawing(assigns) do
    ~H"""
    <svg
      class="entry-art"
      viewBox="0 0 560 620"
      preserveAspectRatio="xMidYMid slice"
      aria-hidden="true"
      focusable="false"
    >
      <defs>
        <clipPath id="lens-clip"><circle cx="292" cy="304" r="154" /></clipPath>
      </defs>
      <g class="lens-far"><.rows /></g>
      <line class="lens-handle" x1="402.88" y1="414.88" x2="504.52" y2="516.52" />
      <circle class="lens-glass" cx="292" cy="304" r="154" />
      <g clip-path="url(#lens-clip)">
        <g class="lens-near" transform="translate(292 304) scale(1.5) translate(-292 -304)">
          <.rows />
        </g>
      </g>
      <circle class="lens-rim" cx="292" cy="304" r="154" />
    </svg>
    """
  end

  # The same rows are the far layer and, scaled up, the layer in the lens.
  defp rows(assigns) do
    assigns =
      assign(
        assigns,
        :rows,
        Enum.with_index(@rows, fn {topic, value}, i -> {topic, value, 40 + i * 36} end)
      )

    ~H"""
    <%= for {topic, value, y} <- @rows do %>
      <text class="lens-topic" x="300" y={y}>{topic}</text>
      <text class="lens-value" x="324" y={y}>{value}</text>
    <% end %>
    """
  end
end
