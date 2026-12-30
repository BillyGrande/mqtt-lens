defmodule MqttLensWeb.TopicsLivePublishFormTest do
  @moduledoc """
  Who sees the send form of `MqttLensWeb.TopicsLive`, and when (ml-orl.8, criteria 1 and 5).

  Spec: features/publish.md, P1.7, P2.2, P3.8, P4.6, P4.7, P4.14, P7.2 and P7.8. The contract of
  the elements is in `MqttLensWeb.PublishPage`.

  Choices that the spec does not name (the strict ones):

    * The static page has no form. With a form there, a browser with no JavaScript would send the
      payload in the URL of a GET request.
    * A user with no permission sees no result of a send event that the client makes by hand.
    * With sending off, a send event is an unknown event: the same `authz_denied` line, no call of
      `MqttLens.Publish` and no line about sending. `LiveEvents.check/2` and `check/3` stay pure
      and know the events. Thus the page decides, from the app env at each event.
    * When the window closes, the form and the draft go away. The page does not only show a text.

  Not async: the tests use registered processes and change the application env.
  """
  use MqttLensWeb.ConnCase, async: false

  import MqttLens.PublisherSetup, only: [publish_calls: 0, topic: 0, wait_until: 2]
  import ExUnit.CaptureLog
  import MqttLensWeb.PublishPage
  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLens.FakePublishClient
  alias MqttLens.Publish
  alias MqttLens.PublishSetup
  alias MqttLensWeb.StoreFixtures
  alias MqttLensWeb.TopicsLive

  @moduletag :capture_log

  # The page reads its notices in each 2 s.
  @tick_wait 8_000
  # Long enough to open a page on a busy machine.
  @short_window 3_000

  @viewer %{roles: ["viewer"], publish_scope: nil, send_window_ms: 0}

  defp html(token) do
    static = logged_in_conn(token) |> get("/") |> html_response(200)
    view = open_page(token)
    {view, comparable(static), comparable(render(view))}
  end

  # A different user for each page, because a user has a limit of sessions.
  defp token(attrs) do
    sub = "form-user-#{System.unique_integer([:positive])}"
    {_page, token} = new_session(Map.put(attrs, :sub, sub))
    token
  end

  # Six events. The last two have a value that is too long and a key too many.
  defp forge(view) do
    prepare(view)
    confirm(view, String.duplicate("0", 32))
    render_hook(view, "confirm_publish", %{"draft" => ""})
    cancel(view)
    prepare(view, topic(), String.duplicate("a", 16_385))
    render_hook(view, "cancel_publish", %{"qos" => "1"})
    # Time for the results.
    Process.sleep(200)
    render(view)
  end

  # The same events, and what they write to the log. A release has the level info.
  defp forge_with_log(view) do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :info)
    {html, log} = with_log(fn -> forge(view) end)
    unknown = capture_log(fn -> render_hook(view, "no_such_event", %{"topic" => "a"}) end)
    Logger.configure(level: level)
    {html, log, denied(unknown)}
  end

  defp denied(log), do: ~r/authz_denied.*/ |> Regex.scan(log) |> List.flatten()

  # With sending off, a send event is an unknown event, as in a version with no sending.
  defp assert_unknown_events(log, unknown) do
    assert [line] = unknown
    assert line =~ "event=unknown reason=unknown_event"
    assert denied(log) == List.duplicate(line, 6)
    refute log =~ "publish"
  end

  describe "criterion 5: the page of today" do
    setup do
      world = start_page_world()
      StoreFixtures.put_message!("lab/a", "1")
      enabled = Application.fetch_env!(:mqtt_lens, :publish)

      # No [publish] table, and a user of today.
      Application.put_env(:mqtt_lens, :publish, nil)
      {_view, static, connected} = html(token(@viewer))
      Application.put_env(:mqtt_lens, :publish, enabled)

      %{world: world, enabled: enabled, today: {static, connected}}
    end

    test "it has nothing about sending", %{today: {static, connected}} do
      for page <- [static, connected] do
        assert page =~ "Signed in as"
        refute page =~ ~r/publish|payload|draft|\bsend\b|log in/i
      end
    end

    test "while sending is off, each user sees it, also after a send event (P2.2)",
         %{today: {static, connected}, enabled: enabled, world: world} do
      session = trace()

      for config <- [
            nil,
            %{enabled | enabled: false},
            %{enabled | enabled: "true"},
            %{enabled | enabled: nil},
            Map.delete(enabled, :enabled),
            %{enabled | enabled: false, require_fresh_login: true}
          ],
          attrs <- [%{}, %{send_window_ms: 0}] do
        Application.put_env(:mqtt_lens, :publish, config)
        {view, first, live} = html(token(attrs))

        assert first == static
        assert live == connected

        {html, log, unknown} = forge_with_log(view)
        assert comparable(html) == connected
        assert_unknown_events(log, unknown)
      end

      assert calls(session) == []
      assert PublishSetup.lines(world) == []
      assert publish_calls() == []
    end

    test "a user with no permission sees it, and each event is refused (P4.14)",
         %{today: {static, connected}, world: world} do
      for attrs <- [
            @viewer,
            %{publish_scope: nil},
            %{publish_scope: PublishSetup.scope([])},
            %{publish_scope: PublishSetup.scope(["lab/test/+/set"], ["lab/#"])}
          ] do
        {view, first, live} = html(token(attrs))
        assert first == static, inspect(attrs)
        assert live == connected, inspect(attrs)
        assert comparable(forge(view)) == connected
      end

      assert publish_calls() == []

      # The checks ran for each event (P4.14, decision 1 of the orchestrator).
      reasons = for line <- PublishSetup.lines(world), do: {line["stage"], line["reason"]}

      assert Enum.sort(reasons) ==
               Enum.sort(
                 [{"prepare", "window_closed"}] ++
                   List.duplicate({"prepare", "not_permitted"}, 3) ++
                   List.duplicate({"confirm", "draft_missing"}, 8)
               )
    end
  end

  # With sending off, the application starts no limits, no audit writer and no connection.
  # A call of MqttLens.Publish would then log publish_audit_failed.
  test "with sending off, an event in a real app is only an unknown event" do
    start_page_world(publish: [enabled: false], limits: :off, device: :off, publisher: :off)
    session = trace([{Sessions, :send_access, 1}, {Publish, :prepare, 3}, {Publish, :confirm, 3}])
    {view, _token} = open()
    before = comparable(render(view))

    {html, log, unknown} = forge_with_log(view)
    assert comparable(html) == before
    assert_unknown_events(log, unknown)
    # Two intervals of the notices.
    Process.sleep(4_200)
    assert comparable(render(view)) == before
    assert publish_calls() == []
    assert calls(session) == [], "a page with sending off reads no send values and calls nothing"
  end

  describe "the form" do
    setup do
      %{world: start_page_world()}
    end

    test "is on the connected page of a user with a permission, and not on the static page" do
      {_page, token} = new_session()
      static = logged_in_conn(token) |> get("/") |> html_response(200)

      assert Enum.empty?(query(static, "#publish"))
      assert Enum.empty?(query(static, "[name=payload], [name=topic]"))

      view = open_page(token)
      assert shows?(view, "#publish #publish-form")
      refute shows?(view, "#publish-draft")
      refute shows?(view, "#publish-window")
      refute shows?(view, "#publish-busy")
      refute shows?(view, "#publish-not-connected")
      assert result(view) == ""
    end

    test "has only a topic and a payload (P4.4, P4.5), and a submit button with no name (P4.6)" do
      {view, _token} = open()
      assert LazyHTML.attribute(query(view, "#publish-form"), "phx-submit") == ["prepare_publish"]

      names = view |> query("#publish-form [name]") |> LazyHTML.attribute("name")
      assert Enum.sort(names) == ["payload", "topic"]
      assert shows?(view, "#publish-form input[type=text][name=topic]")
      assert shows?(view, "#publish-form textarea[name=payload]")
      assert Enum.count(query(view, "#publish-form button[type=submit]")) == 1
      assert Enum.count(query(view, "#publish-form :is(input, textarea, select)")) == 2
    end

    # P4.7. A browser cuts a paste at maxlength with no message, and an empty payload is valid.
    test "has no phx-change and no rule that changes or stops a valid message" do
      {view, _token} = open()

      for attribute <- ["phx-change", "phx-auto-recover", "phx-trigger-action", "action"] do
        refute shows?(view, "#publish [#{attribute}]"), attribute
      end

      for attribute <- ["maxlength", "pattern"],
          do: refute(shows?(view, "#publish-form [#{attribute}]"), attribute)

      refute shows?(view, "#publish-form textarea[required]")
    end

    test "gives each field a name for a screen reader" do
      {view, _token} = open()

      for name <- ["topic", "payload"] do
        field = query(view, "#publish-form [name=#{name}]")
        label = Enum.concat(LazyHTML.attribute(field, "aria-label"), labels(view, field))
        assert [text | _] = label
        assert squish(text) != ""
      end
    end

    test "a submit of the form gives the confirmation" do
      {view, _token} = open()

      view
      |> form("#publish-form", %{"topic" => topic(), "payload" => "a\nb"})
      |> render_submit()

      assert wait_until(fn -> shows?(view, "#publish-draft") end, 3_000)
      assert text(view, "#publish-draft-topic") == topic()
      assert text(view, "#publish-draft-payload") == "a⟨U+000A⟩b"
    end

    test "P4.7: query parameters fill nothing, and prepare and send nothing", %{world: world} do
      session = trace()
      {_page, token} = new_session()

      query =
        URI.encode_query(%{
          "topic" => topic(),
          "payload" => "QUERY-1",
          "draft" => "QUERY-2",
          "event" => "confirm_publish"
        })

      static = logged_in_conn(token) |> get("/?" <> query) |> html_response(200)
      view = open_page(token, "/?" <> query)

      for page <- [static, render(view)] do
        refute page =~ "QUERY-"
        refute page =~ topic()
      end

      refute shows?(view, "#publish-draft")
      assert calls(session) == []
      assert PublishSetup.lines(world) == []
    end

    test "P1.7: the view filter has no effect on it" do
      {view, _token} = open()
      render_submit(view, "set_filter", %{"filter" => "other/#"})

      assert shows?(view, "#publish-form")
      draft!(view)
      refute shows?(view, "#publish-draft-unreadable")
    end

    test "P8.1: the page shows no role, no filter and no detail of the broker" do
      {view, _token} = open()
      draft!(view)

      for value <- ["lab-tester", "lab/test/+/set", "broker.example.org", "lens-send"],
          do: refute(render(view) =~ value, value)
    end
  end

  describe "P3.8: the state of the send connection" do
    test "shows in the form when the page opens with no connection" do
      start_page_world(publisher: :off)
      {view, _token} = open()

      assert shows?(view, "#publish-form")
      assert squish(text(view, "#publish-not-connected")) != ""
      refute render(view) =~ "broker.example.org"
    end

    test "shows after the connection is lost, with no event of the user" do
      %{client: client} = start_page_world(publisher: [backoff: fn _attempt -> 60_000 end])
      {view, _token} = open()
      refute shows?(view, "#publish-not-connected")

      FakePublishClient.exit_client(client, :closed)
      assert wait_until(fn -> shows?(view, "#publish-not-connected") end, @tick_wait)
      assert shows?(view, "#publish-form")
    end
  end

  describe "P7.2: the send window" do
    setup do
      %{world: start_page_world()}
    end

    defp assert_closed(view, link) do
      assert squish(text(view, "#publish-window")) =~ "Log in again to send."
      assert LazyHTML.attribute(query(view, "#publish-window a"), "href") == [link]
      # A normal HTTP request, not a navigation of LiveView.
      refute shows?(view, "#publish-window a[data-phx-link]")
      refute shows?(view, "#publish-form")
      refute shows?(view, "#publish-draft")
    end

    test "a page that opens after its end shows the text and the link to the login" do
      {view, _token} = open(%{send_window_ms: 0})
      assert_closed(view, "/auth/login")
    end

    test "P7.8: with require_fresh_login the link asks for a real login" do
      change_publish(require_fresh_login: true)
      {view, _token} = open(%{send_window_ms: 0})
      assert_closed(view, "/auth/login?send=1")
    end

    test "its end shows on the open page with no reload, and reading goes on" do
      StoreFixtures.put_message!("lab/a", "READ-1")
      {view, _token} = open(%{send_window_ms: @short_window})
      id = draft!(view)
      assert shows?(view, "#publish-form")

      assert wait_until(fn -> shows?(view, "#publish-window") end, @tick_wait)
      assert_closed(view, "/auth/login")

      confirm(view, id)
      await_result(view, ~r/^Not sent\./)
      assert publish_calls() == []

      render_click(view, "select_topic", %{"topic" => "lab/a"})
      assert text(view, "#detail-payload") =~ "READ-1"
    end

    test "a batch of messages reads no session" do
      {view, _token} = open()
      session = trace([{Sessions, :send_access, 1}])
      %{seq: seq} = StoreFixtures.put_message!("lab/a", "1")

      for _ <- 1..40 do
        message = {:mqtt_lens, :batch, [{"lab/a", seq}]}
        :ok = Phoenix.PubSub.broadcast(MqttLens.PubSub, "mqtt_lens:messages", message)
        render(view)
      end

      # A tick can come in this time.
      assert length(calls(session)) <= 2
    end
  end

  # SECURITY: no controller, plug or component gets to the send function.
  test "only the page uses the one send function" do
    {:ok, modules} = :application.get_key(:mqtt_lens, :modules)

    users =
      for module <- modules,
          String.starts_with?(Atom.to_string(module), "Elixir.MqttLensWeb."),
          source = to_string(module.module_info(:compile)[:source]),
          String.starts_with?(Path.relative_to_cwd(source), "lib/"),
          beam = Application.app_dir(:mqtt_lens, "ebin/#{module}.beam"),
          {:ok, {_, [atoms: atoms]}} = :beam_lib.chunks(to_charlist(beam), [:atoms]),
          List.keymember?(atoms, Publish, 1),
          do: module

    assert users == [TopicsLive]
  end

  defp labels(view, field) do
    for id <- LazyHTML.attribute(field, "id"),
        label <- query(view, "#publish-form label[for='#{id}']"),
        do: LazyHTML.text(label)
  end
end
