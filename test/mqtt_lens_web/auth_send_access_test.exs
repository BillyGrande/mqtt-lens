defmodule MqttLensWeb.AuthSendAccessTest do
  @moduledoc """
  How a page gets the values of the send checks from `MqttLensWeb.Auth` (ml-orl.6).

  Spec: features/publish.md, rules P1.7, P6.2, P6.12, P7.3 and P7.5, and check 4 of section 4.

  Contract under test. `on_mount(:require_session, ...)` with a valid session also assigns:

    * `send_access`: a 0-arity function. Each call reads the session again from
      `MqttLens.Auth.Sessions` and gives the result of `Sessions.send_access/1` for the token
      of the page. It holds the token in its closure, so no assign shows the token.
    * `session_ref`: the value of the session at the start of the page. The page needs it for
      the audit line of a session that ended (P6.2).

  Not async: the tests replace the registered process `MqttLens.Auth.Sessions`.
  """
  use MqttLensWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role

  @window 15 * 60_000
  @topic "lab/test/a/set"

  setup do
    clock = start_test_sessions()

    {:ok, role} =
      Role.new(%{
        "name" => "lab-tester",
        "groups" => ["/testers"],
        "allow" => ["lab/#"],
        "deny" => [],
        "publish" => ["lab/test/+/set"]
      })

    token =
      create_session!(%{
        scope: MqttLens.Authz.compile([role], ["/testers"]),
        publish_scope: PublishScope.compile([role], ["/testers"]),
        send_window_ms: @window
      })

    %{clock: clock, token: token}
  end

  defp open(token) do
    {:ok, view, _html} = live(logged_in_conn(token), "/")
    view
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  test "the page gets send_access and session_ref", %{token: token} do
    assigns = assigns(open(token))

    assert is_function(assigns.send_access, 0)
    assert {:ok, access} = assigns.send_access.()
    assert {:ok, access} == Sessions.send_access(token)
    assert PublishScope.permits?(access.publish_scope, @topic)
    assert access.send_window == {:open, @window}
    assert assigns.session_ref == access.session_ref
  end

  test "each call reads the session again", %{token: token, clock: clock} do
    send_access = assigns(open(token)).send_access
    assert {:ok, %{send_window: {:open, _}}} = send_access.()

    set_time(clock, t0() + @window)
    assert {:ok, %{send_window: :closed}} = send_access.()
  end

  test "after the session is deleted, an open page gets an error", %{token: token} do
    send_access = assigns(open(token)).send_access
    assert {:ok, _} = send_access.()

    wipe_sessions_silently()
    assert {:error, _} = send_access.()
  end

  test "the page of an other session gets its own values", %{token: token} do
    other = create_session!(%{sub: "user-2"})
    assigns = assigns(open(other))

    assert {:ok, access} = assigns.send_access.()
    assert access.sub == "user-2"
    refute PublishScope.permits?(access.publish_scope, @topic)
    refute assigns.session_ref == assigns(open(token)).session_ref
  end

  test "the view filter and the events of the page change nothing (P1.7, P7.1)",
       %{token: token, clock: clock} do
    view = open(token)
    set_time(clock, t0() + 60_000)

    for filter <- ["other/#", "lab/test/b/#", ""] do
      render_submit(view, "set_filter", %{"filter" => filter})
      assert {:ok, access} = assigns(view).send_access.()
      assert PublishScope.permits?(access.publish_scope, @topic)
      refute PublishScope.permits?(access.publish_scope, "other/a")
      assert access.send_window == {:open, @window - 60_000}
    end

    # The events were an activity of the session.
    assert {:ok, %{last_active_at: at}} = Sessions.lookup(token)
    assert at == t0() + 60_000
  end

  test "SECURITY: no assign shows the token or the socket ID", %{token: token} do
    text = inspect(assigns(open(token)), limit: :infinity, printable_limit: :infinity)

    refute text =~ token
    refute text =~ socket_id(token)
  end

  test "SECURITY: a session_ref in place of the token opens no page", %{token: token} do
    {:ok, %{session_ref: ref}} = Sessions.send_access(token)
    session = Map.put(session_for(token), token_key(token), ref)
    conn = Plug.Test.init_test_session(build_conn(), session)

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")
  end
end
