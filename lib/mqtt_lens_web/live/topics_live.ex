defmodule MqttLensWeb.TopicsLive do
  @moduledoc """
  The "/" page. A stub until milestone M6 builds the topic tree. It shows
  only the name of the signed-in user (HEEx escapes it).
  """
  use MqttLensWeb, :live_view

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <p>Signed in as {@current_user.name}</p>
    """
  end
end
