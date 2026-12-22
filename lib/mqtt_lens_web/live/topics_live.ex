defmodule MqttLensWeb.TopicsLive do
  @moduledoc """
  The "/" page. A stub until milestone M6 builds the topic tree. It shows
  only the name of the signed-in user (HEEx escapes it) and the logout form.

  The logout form is a normal HTTP form, not a LiveView event: only an HTTP
  response can clear the session cookie.
  """
  use MqttLensWeb, :live_view

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(%{limit_reached: true} = assigns) do
    ~H"""
    <p>Too many open tabs. Close a tab and reload.</p>
    """
  end

  def render(assigns) do
    ~H"""
    <p>Signed in as {@current_user.name}</p>
    <.form for={%{}} action={~p"/auth/logout"} method="delete">
      <button type="submit">Log out</button>
    </.form>
    """
  end
end
