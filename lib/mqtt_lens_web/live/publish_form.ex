defmodule MqttLensWeb.PublishForm do
  @moduledoc """
  The state of the send form of `MqttLensWeb.TopicsLive` (features/publish.md, sections 4, 7
  and 8). It holds no rule of a send: `MqttLens.Publish` does all checks. This module calls
  nothing of it.

  The state is one plain map:

    * `mode`: `:unread` (no read of the session yet), `:none` (no permission to send), `:open`
      or `:closed` (the send window). The page shows the form only for the last two.
    * `draft`: `nil` or the `MqttLens.Publish.Draft` of the confirmation. Only this value
      holds a topic and a payload, and its `inspect/1` shows none.
    * `prepare`: the reference of the newest `prepare_publish` that is in work.
    * `sends`: the number of confirms with a draft that are in work.
    * `result`: `nil`, `{:send, text}` (the result of a confirm with a draft) or
      `{:other, text}`.

  The window of a session never opens again, so `:closed` and `:none` are not read again.
  """

  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Publish.Draft
  alias MqttLens.Publisher

  @unknown "The result is not known. The message was possibly sent. Check before you send it again."

  @cannot_send "Not sent. You cannot send to this topic."
  @check_failed "Not sent. The app could not check the request."
  @too_long "Not sent. The topic or the payload is too long."

  # P8.1: no text has a role, a filter or a detail of the broker.
  @refusals %{
    rate_limited: "Not sent. You sent too many requests. Wait a moment and try again.",
    draft_missing: "Not sent. There is no message to confirm. Prepare it again.",
    draft_expired: "Not sent. The confirmation is too old. Prepare the message again.",
    sending_off: "Not sent. Sending is off.",
    session_ended: "Not sent. Your session ended. Log in again.",
    window_closed: "Not sent. Log in again to send.",
    topic_invalid: "Not sent. The topic is not valid.",
    payload_too_large: "Not sent. The payload is too large.",
    not_permitted: @cannot_send,
    topic_not_allowed: @cannot_send,
    rate_limited_total: "Not sent. The app sends too many messages now. Wait a moment.",
    not_connected: "Not sent. The app has no connection to the broker for sending.",
    audit_failed: "Not sent. The app could not write the audit record.",
    expired: "Not sent. The app did not send in time. Try again.",
    check_failed: @check_failed
  }

  @type t :: %{
          mode: :unread | :none | :open | :closed,
          connected?: boolean(),
          draft: Draft.t() | nil,
          unreadable?: boolean(),
          prepare: reference() | nil,
          sends: non_neg_integer(),
          result: {:send | :other, String.t()} | nil
        }

  @doc "The state of a new page. It shows nothing."
  @spec new() :: t()
  def new do
    %{
      mode: :unread,
      connected?: false,
      draft: nil,
      unreadable?: false,
      prepare: nil,
      sends: 0,
      result: nil
    }
  end

  @doc "`true` when the page has the element of the send form."
  @spec shown?(t()) :: boolean()
  def shown?(%{mode: mode}), do: mode in [:open, :closed]

  @doc """
  Reads the permission, the send window and the state of the send connection. `send_access` is
  the assign of `MqttLensWeb.Auth`. Only for a connected page with sending on.
  """
  @spec refresh(t(), (-> term())) :: t()
  def refresh(%{mode: mode} = form, _send_access) when mode in [:none, :closed], do: form

  def refresh(form, send_access) do
    case send_access.() do
      {:ok, %{publish_scope: scope, send_window: window}} -> apply_access(form, scope, window)
      # The session ended. The hook of MqttLensWeb.Auth closes the page.
      {:error, _reason} -> form
    end
  catch
    # Auth.Sessions gave no answer. The next tick reads again.
    :exit, _reason -> drop(%{form | mode: :unread})
  end

  defp apply_access(form, scope, window) do
    cond do
      not PublishScope.permits_any?(scope) -> drop(%{form | mode: :none})
      match?({:open, ms} when ms > 0, window) -> %{connected(form) | mode: :open}
      true -> drop(%{form | mode: :closed})
    end
  end

  # No draft, and the result of a prepare that is in work is void.
  defp drop(form), do: %{form | draft: nil, prepare: nil}

  defp connected(form), do: %{form | connected?: Publisher.status() == :connected}

  @doc "A new `prepare_publish` starts. It removes the old draft (P4.9)."
  @spec prepare(t(), reference()) :: t()
  def prepare(form, ref), do: %{connected(form) | draft: nil, prepare: ref}

  @doc """
  The result of a prepare. Only the newest one counts. `scope` is the scope of the session,
  not the view filter (P8.4).
  """
  @spec prepared(t(), reference(), term(), Authz.Scope.t()) :: t()
  def prepared(%{prepare: ref} = form, ref, result, scope) do
    form = %{form | prepare: nil}

    case result do
      {:ok, %Draft{} = draft} when form.mode == :open ->
        %{form | draft: draft, unreadable?: not Authz.visible?(scope, draft.topic)}

      {:ok, %Draft{}} ->
        form

      {:refused, reason} ->
        %{form | result: {:other, refusal(reason)}}

      {:exit, _reason} ->
        %{form | result: {:other, @check_failed}}
    end
  end

  def prepared(form, _ref, _result, _scope), do: form

  @doc """
  Takes the draft out of the state for a `confirm_publish` with `id` (P4.10). The second
  value is `true` when the page had the draft with this ID. A different ID removes the draft
  too.
  """
  @spec take_draft(t(), String.t()) :: {Draft.t() | nil, boolean(), t()}
  def take_draft(%{draft: draft} = form, id) do
    form = %{connected(form) | draft: nil}

    case draft do
      %Draft{id: ^id} -> {draft, true, %{form | sends: form.sends + 1, result: nil}}
      _other -> {draft, false, form}
    end
  end

  @doc """
  The result of a confirm. A confirm with no draft never replaces the text of a send (P8.2),
  also not while the send is in work.
  """
  @spec confirmed(t(), boolean(), term()) :: t()
  def confirmed(form, true, result),
    do: %{form | sends: form.sends - 1, result: {:send, text(result)}}

  def confirmed(%{sends: 0, result: {:send, _text}} = form, false, _result), do: form
  def confirmed(%{sends: 0} = form, false, result), do: %{form | result: {:other, text(result)}}
  def confirmed(form, false, _result), do: form

  @doc "`cancel_publish`: no draft, and the result of a prepare that is in work is void."
  @spec cancel(t()) :: t()
  def cancel(form), do: drop(form)

  @doc """
  A `prepare_publish` with a topic or a payload that is too long. Only a page with the form
  shows a text, and not while a send is in work.
  """
  @spec too_long(t()) :: t()
  def too_long(%{mode: :open, sends: 0} = form),
    do: %{drop(form) | result: {:other, @too_long}}

  def too_long(%{mode: :open} = form), do: drop(form)
  def too_long(form), do: form

  # The time is that of the answer of the call.
  defp text(:sent) do
    "Given to the broker connection at #{Calendar.strftime(DateTime.utc_now(), "%H:%M:%S")} " <>
      "UTC. The app cannot know if or when the broker or a device receives it. " <>
      "A device can get it late."
  end

  defp text(:unknown), do: @unknown
  defp text({:refused, reason}), do: refusal(reason)

  defp refusal(reason), do: Map.get(@refusals, reason, @check_failed)
end
