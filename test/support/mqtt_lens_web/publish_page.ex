defmodule MqttLensWeb.PublishPage do
  @moduledoc """
  Shared helpers and the contract of the send form of `MqttLensWeb.TopicsLive` (ml-orl.8).

  Spec: features/publish.md, sections 4, 5, 7 and 8, and the ORCHESTRATOR comment of
  2026-12-30 on ml-orl.8.

  ## Elements

  All elements are in `#publish`. The page has `#publish` only when it is connected, sending is
  on, and the session has a permission to send (`PublishScope.permits_any?/1`). In each other
  case the page is the same as with no `[publish]` table, also after a send event.

    * `#publish-form`: the form, with `phx-submit="prepare_publish"`, an input `topic` and a
      textarea `payload`, each with an `aria-label` or a `label[for]`. It is there only while the
      send window is open.
    * `#publish-window`: the text `Log in again to send.` and the link to the login. It is there
      only while the send window is closed. Then the page has no form and no draft.
    * `#publish-not-connected`: a text, only while `Publisher.status/0` is `:not_connected`.
    * `#publish-draft`: the confirmation, only while the page has a draft. In it:
        - `#publish-draft-topic` and `#publish-draft-payload`: only the text of P4.8, with no
          white space that the template adds,
        - `#publish-draft-size`: `N bytes`,
        - `#publish-draft-unreadable`: a text, only when the scope of the session (not the view
          filter) does not show the topic (P8.4),
        - a button with `phx-click="confirm_publish"` and `phx-value-draft`, and a button with
          `phx-click="cancel_publish"`.
    * `#publish-busy`: a text, only while a confirm that had a draft is in work.
    * `#publish-result`: the text of section 8 of the last result. No text: no result. When
      `LiveEvents` rejects a `prepare_publish` with `too_long` and the page has the form, it is
      `too_long_text/0`, but not while a send is in work. The old draft goes away. No other
      rejected event gives a text.

  ## The assigns that the tests use

  `current_user`, `session_ref` and `send_access` of `MqttLensWeb.Auth`. The page reads them at
  each event. Some tests replace `send_access`. The draft is a `%MqttLens.Publish.Draft{}` in the
  assigns, or in a plain map in the assigns: `age_draft/2` looks for it there.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import MqttLens.PublisherSetup, only: [topic: 0, wait_until: 1, wait_until: 2]
  import MqttLensWeb.ConnCase, only: [logged_in_conn: 1]
  # `live/2` uses `get/2`.
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias MqttLens.Publish
  alias MqttLens.Publish.Draft
  alias MqttLens.PublishSetup
  alias MqttLensWeb.LiveLimits
  alias MqttLensWeb.StoreFixtures
  alias MqttLensWeb.TopicsLive
  alias Phoenix.Socket.V2.JSONSerializer

  @endpoint MqttLensWeb.Endpoint

  @sent ~r/\AGiven to the broker connection at (?:\d{4}-\d\d-\d\d )?(\d\d:\d\d:\d\d)(?:\.\d{3})? UTC\. The app cannot know if or when the broker or a device receives it\. A device can get it late\.\z/

  @doc "The text of `sent`. The group is the time."
  def sent_text, do: @sent

  @doc "The text of `unknown`."
  def unknown_text,
    do: "The result is not known. The message was possibly sent. Check before you send it again."

  @doc "The text after LiveEvents rejects a `prepare_publish` with `too_long`."
  def too_long_text, do: "Not sent. The topic or the payload is too long."

  # --- setup --------------------------------------------------------------------------------

  @doc """
  The parts of a send (`MqttLens.PublishSetup.start_world/1`), a Store, and an event limit of
  the page that no test reaches.
  """
  def start_page_world(opts \\ []) do
    put_env(LiveLimits, events_per_second: 100_000)
    put_env(TopicsLive, tree_interval_ms: 20)
    StoreFixtures.start_test_store()
    PublishSetup.start_world(opts)
  end

  @doc "Put a value in the app env until the end of the test."
  def put_env(key, value) do
    original = Application.fetch_env(:mqtt_lens, key)
    Application.put_env(:mqtt_lens, key, value)

    on_exit(fn ->
      case original do
        {:ok, old} -> Application.put_env(:mqtt_lens, key, old)
        :error -> Application.delete_env(:mqtt_lens, key)
      end
    end)
  end

  @doc "Change keys of the app env `:publish`. `start_world/1` puts the old value back."
  def change_publish(changes) do
    config = Application.fetch_env!(:mqtt_lens, :publish)
    Application.put_env(:mqtt_lens, :publish, Map.merge(config, Map.new(changes)))
  end

  @doc "A connected page of a new session that can send and can read `lab/#`."
  def open(attrs \\ %{}) do
    {_page, token} = new_session(attrs)
    {open_page(token), token}
  end

  @doc "The session of `open/1`."
  def new_session(attrs \\ %{}) do
    %{scope: StoreFixtures.scope(["lab/#"])}
    |> Map.merge(Map.new(attrs))
    |> PublishSetup.sender()
  end

  @doc "A connected page of a session."
  def open_page(token, path \\ "/") do
    {:ok, view, _html} = live(logged_in_conn(token), path)
    view
  end

  # --- events -------------------------------------------------------------------------------

  @doc "The event `prepare_publish`, as a client sends it."
  def prepare(view, topic \\ topic(), payload \\ "on"),
    do: render_hook(view, "prepare_publish", %{"topic" => topic, "payload" => payload})

  @doc "The event `confirm_publish`."
  def confirm(view, id), do: render_hook(view, "confirm_publish", %{"draft" => id})

  @doc "The event `cancel_publish`."
  def cancel(view), do: render_hook(view, "cancel_publish", %{})

  @doc "Prepare a message and wait for its draft. Returns the ID."
  def draft!(view, topic \\ topic(), payload \\ "on") do
    old = draft_id(view)
    prepare(view, topic, payload)

    assert wait_until(fn -> draft_id(view) not in [nil, old] end),
           "no new draft, result: #{inspect(result(view))}"

    draft_id(view)
  end

  @doc """
  A function that puts frames of events in the mailbox of the page and does not wait.
  `render_hook/3` waits for the page before each event, so with it no two events wait at the
  same time. The test client drops the changes of the page in the answers to these frames. Thus
  do not read the page after them.
  """
  def send_frames(view, event, params, count) do
    %{topic: topic} = :sys.get_state(view.pid)
    fn -> for(_ <- 1..count, do: send_frame(view.pid, topic, event, params)) end
  end

  defp send_frame(pid, topic, event, params) do
    ref = "publish-#{System.unique_integer([:positive])}"
    payload = %{"type" => "hook", "event" => event, "value" => params}
    frame = Jason.encode!(["1", ref, topic, "event", payload])
    send(pid, JSONSerializer.decode!(frame, opcode: :text))
  end

  # --- the page -----------------------------------------------------------------------------

  @doc "The elements of the page for a selector."
  def query(%{pid: _} = view, selector), do: view |> render() |> query(selector)

  def query(html, selector) when is_binary(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  @doc "The page has one or more elements for this selector."
  def shows?(view, selector), do: not Enum.empty?(query(view, selector))

  @doc "The exact text of one element, or `nil`."
  def text(view, selector) do
    nodes = query(view, selector)
    if Enum.empty?(nodes), do: nil, else: LazyHTML.text(nodes)
  end

  @doc "The text of the last result, or an empty string."
  def result(view), do: view |> text("#publish-result") |> squish()

  @doc "The text with one space for each group of white space."
  def squish(nil), do: ""
  def squish(text), do: text |> String.split() |> Enum.join(" ")

  @doc "The ID in the button `Send`, or `nil`."
  def draft_id(view) do
    view
    |> query(~s{#publish-draft button[phx-click="confirm_publish"]})
    |> LazyHTML.attribute("phx-value-draft")
    |> List.first()
  end

  @doc "Wait until the text of the result matches."
  def await_result(view, expected, timeout \\ 3_000) do
    assert wait_until(fn -> matches?(result(view), expected) end, timeout),
           "expected #{inspect(expected)}, got: #{inspect(result(view))}"

    result(view)
  end

  defp matches?(text, %Regex{} = regex), do: text =~ regex
  defp matches?(text, expected), do: text == expected

  @doc "The HTML of the page with no value that is different for each session."
  def comparable(html) do
    page = query(html, ".topics-page")
    refute Enum.empty?(page), "no .topics-page in: #{html}"

    page
    |> LazyHTML.to_html()
    |> String.replace(~r/<input[^>]*name="_csrf_token"[^>]*>/, "<csrf>")
    |> String.replace(~r/ data-phx-[a-z-]+="[^"]*"/, "")
  end

  # --- control of the calls -------------------------------------------------------------------

  @doc """
  Replace the assign `send_access` with `fun`. `fun` gets the real function. Only
  `MqttLens.Publish` gets the answer of `fun`: a read of the page itself, also in a task of the
  page, gets the real answer.
  """
  def replace_access(view, fun) do
    page = view.pid

    :sys.replace_state(page, fn state ->
      update_in(state.socket.assigns.send_access, &answer(&1, page, fun))
    end)

    :ok
  end

  # The helper of MqttLens.Publish is no Task, so it has no callers.
  defp answer(real, page, fun) do
    fn -> if self() == page or Process.get(:"$callers"), do: real.(), else: fun.(real) end
  end

  @doc """
  Each later call of `MqttLens.Publish` stops at check 4 and sends `{:reads, pid}` to the test.
  It goes on after `release/1`.
  """
  def hold_calls(view) do
    test = self()

    replace_access(view, fn real ->
      send(test, {:reads, self()})

      receive do
        :release -> real.()
      after
        10_000 -> real.()
      end
    end)
  end

  @doc "The next call that waits at check 4."
  def await_held do
    assert_receive {:reads, pid}, 2_000
    pid
  end

  @doc "Let a call go on, and wait until the page had time to handle its result."
  def release(pid) do
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
    Process.sleep(100)
  end

  @doc "Change the time of each draft in the state of the page."
  def age_draft(view, ms) do
    test = self()

    :sys.replace_state(view.pid, fn state ->
      update_in(state.socket.assigns, &age(&1, ms, test))
    end)

    assert_received :aged, "no %MqttLens.Publish.Draft{} in the assigns"
    :ok
  end

  defp age(%Draft{} = draft, ms, test) do
    send(test, :aged)
    %{draft | made_at: draft.made_at - ms}
  end

  defp age(%{} = map, ms, test) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, age(value, ms, test)} end)

  defp age(value, _ms, _test), do: value

  @doc "Trace the calls of these functions in all processes, except the test process."
  def trace(mfas \\ [{Publish, :prepare, 3}, {Publish, :confirm, 3}]) do
    session = :trace.session_create(:publish_page_probe, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)

    for {module, _name, _arity} = mfa <- mfas do
      {:module, ^module} = Code.ensure_loaded(module)
      assert :trace.function(session, mfa, true, [:local]) == 1, "no function #{inspect(mfa)}"
    end

    :trace.process(session, :all, true, [:call])
    session
  end

  @doc "The calls until now: `{pid, function, arguments}`, oldest first."
  def calls(session) do
    ref = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^ref}, 2_000
    drain_calls()
  end

  defp drain_calls do
    receive do
      {:trace, pid, :call, {_module, name, args}} -> [{pid, name, args} | drain_calls()]
    after
      0 -> []
    end
  end

  @doc """
  Kill the process of a call. The page is linked to it, so the page gives up the link first, as
  LiveView does for a call that raises.
  """
  def kill_call(view, pid) do
    assert pid != view.pid, "the page itself calls MqttLens.Publish"

    :sys.replace_state(view.pid, fn state ->
      Process.unlink(pid)
      state
    end)

    Process.exit(pid, :kill)
  end
end
