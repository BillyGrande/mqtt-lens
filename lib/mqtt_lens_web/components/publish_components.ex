defmodule MqttLensWeb.PublishComponents do
  @moduledoc """
  The send form, the confirmation and the result of `MqttLensWeb.TopicsLive`
  (features/publish.md, sections 4, 7 and 8). The state comes from
  `MqttLensWeb.PublishForm`.

  The confirmation shows exactly what the app will send (P4.8). The text is made here, from
  the draft, so no assign holds it. HEEx escapes all of it.
  """
  use Phoenix.Component
  use MqttLensWeb, :verified_routes

  alias MqttLens.Display

  # Unicode White_Space with no U+0020. The display escape set has the controls; these stay.
  @white_space Enum.map(
                 [0x00A0, 0x1680] ++
                   Enum.to_list(0x2000..0x200A) ++ [0x2028, 0x2029, 0x202F, 0x205F, 0x3000],
                 &<<&1::utf8>>
               )
  @space_mark "⟨U+0020⟩"

  attr :form, :map, required: true, doc: "the state of `MqttLensWeb.PublishForm`"

  def publish_section(assigns) do
    ~H"""
    <section id="publish" class="publish" aria-labelledby="publish-title">
      <h2 id="publish-title">Send a message</h2>
      <div :if={@form.mode == :closed} id="publish-window" class="publish-window">
        <p>Log in again to send.</p>
        <a href={login_path()} class="topics-button publish-button">Log in again</a>
      </div>
      <.publish_form :if={@form.mode == :open} connected?={@form.connected?} />
      <.confirmation
        :if={@form.draft}
        draft={@form.draft}
        unreadable?={@form.unreadable?}
        busy?={@form.sends > 0}
      />
      <p :if={@form.sends > 0} id="publish-busy" role="status">The app sends the message.</p>
      <div role="status">
        <div :if={@form.result} class="publish-last">
          <p class="topics-muted">Last result</p>
          <p id="publish-result">{elem(@form.result, 1)}</p>
        </div>
      </div>
    </section>
    """
  end

  attr :connected?, :boolean, required: true

  # The fields are out of the patch: else LiveView sets a field with no focus back to the
  # value of the server, and live updates come while the user types. There is no phx-change,
  # so no form recovery sends a payload (P4.7).
  defp publish_form(assigns) do
    ~H"""
    <p :if={!@connected?} id="publish-not-connected" class="detail-notice">
      The app has no connection to the broker for sending.
    </p>
    <form id="publish-form" class="publish-form" phx-submit="prepare_publish">
      <div id="publish-fields" phx-update="ignore" class="publish-fields">
        <label for="publish-topic">Topic</label>
        <input
          id="publish-topic"
          type="text"
          name="topic"
          autocomplete="off"
          autocapitalize="off"
          autocorrect="off"
          spellcheck="false"
        />
        <label for="publish-payload">Payload</label>
        <textarea
          id="publish-payload"
          name="payload"
          rows="3"
          autocomplete="off"
          autocapitalize="off"
          autocorrect="off"
          spellcheck="false"
        ></textarea>
      </div>
      <button type="submit" class="topics-button publish-button">Check message</button>
    </form>
    """
  end

  attr :draft, :map, required: true
  attr :unreadable?, :boolean, required: true
  attr :busy?, :boolean, required: true

  defp confirmation(assigns) do
    ~H"""
    <div id="publish-draft" class="publish-draft">
      <h3>Confirm the message</h3>
      <p class="topics-muted">Topic</p>
      <div id="publish-draft-topic" class="publish-exact" phx-no-format>{exact(@draft.topic)}</div>
      <p class="topics-muted">Payload</p>
      <div id="publish-draft-payload" class="publish-exact" phx-no-format>{exact(@draft.payload)}</div>
      <p class="detail-meta">
        <span id="publish-draft-size">{byte_size(@draft.payload)} bytes</span>
        <span>QoS 0</span>
        <span>not retained</span>
      </p>
      <p :if={@unreadable?} id="publish-draft-unreadable" class="detail-notice">
        You cannot read this topic. The page shows no message of it.
      </p>
      <div class="publish-actions">
        <button
          type="button"
          class="topics-button publish-button publish-send"
          phx-click="confirm_publish"
          phx-value-draft={@draft.id}
          disabled={@busy?}
        >
          Send
        </button>
        <button type="button" class="topics-button publish-button" phx-click="cancel_publish">
          Cancel
        </button>
      </div>
    </div>
    """
  end

  # P4.8: the escape rule for topic names, then each other white space, then each space at
  # the start and at the end.
  defp exact(text) do
    shown = text |> Display.sanitize() |> String.replace(@white_space, &mark/1)
    inner = String.trim_leading(shown, " ")
    leading = byte_size(shown) - byte_size(inner)
    middle = String.trim_trailing(inner, " ")
    trailing = byte_size(inner) - byte_size(middle)

    IO.iodata_to_binary([
      String.duplicate(@space_mark, leading),
      middle,
      String.duplicate(@space_mark, trailing)
    ])
  end

  defp mark(<<code::utf8>>) do
    "⟨U+" <> String.pad_leading(Integer.to_string(code, 16), 4, "0") <> "⟩"
  end

  # P7.8: with require_fresh_login, the link asks for a real login.
  defp login_path do
    case Application.get_env(:mqtt_lens, :publish) do
      %{require_fresh_login: true} -> ~p"/auth/login?send=1"
      _other -> ~p"/auth/login"
    end
  end
end
