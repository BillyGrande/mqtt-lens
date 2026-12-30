defmodule MqttLens.Publish do
  @moduledoc """
  The one way to a send. Each send goes through `confirm/3`.

  The checks, in this sequence, with the first failure as the reason (features/publish.md,
  section 4):

  1. the limit of the user (`:rate_limited`)
  2. the draft (`:draft_missing`, `:draft_expired`)
  3. sending is on (`:sending_off`)
  4. the session, read again (`:session_ended`)
  5. the send window (`:window_closed`)
  6. the topic and the payload (`:topic_invalid`, `:payload_too_large`)
  7. the permission of the session and `allowed_topics` (`:not_permitted`,
     `:topic_not_allowed`)
  8. the limit of the full app (`:rate_limited_total`)
  9. the send connection (`:not_connected`)
  10. the `publish_start` line of the audit (`:audit_failed`)
  11. the deadline, in `MqttLens.Publisher` (`:expired`)

  `prepare/3` does checks 1 and 3 to 7. `confirm/3` does all of them.

  A check that raises or gets no answer is `:check_failed`. The checks before the audit line
  have 2 s together. The complete call takes at most 6 s. After the request goes to the send
  process, a result that is not known is `:unknown`, never a refusal that the app invents.

  Each refusal and each send has a `publish_result` line. Only `audit_failed` has none.

  `page` is a map with the assigns `:current_user`, `:session_ref` and `:send_access`.

  Spec: features/publish.md, sections 4 to 6.
  """

  alias MqttLens.Audit
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Topic
  alias MqttLens.Display
  alias MqttLens.Publish.Draft
  alias MqttLens.Publish.Limits
  alias MqttLens.Publisher

  @draft_ms 60_000
  @max_topic_bytes 1_024
  # The time of the send process ends here, so that 1 s stays for the result line.
  @send_until_ms 5_000

  @type reason ::
          :rate_limited
          | :draft_missing
          | :draft_expired
          | :sending_off
          | :session_ended
          | :window_closed
          | :topic_invalid
          | :payload_too_large
          | :not_permitted
          | :topic_not_allowed
          | :rate_limited_total
          | :not_connected
          | :audit_failed
          | :expired
          | :check_failed

  @doc "Do checks 1 and 3 to 7 and make a draft. It sends nothing."
  @spec prepare(term(), term(), term()) :: {:ok, Draft.t()} | {:refused, reason()}
  def prepare(page, topic, payload) do
    deadline = Publisher.new_deadline()
    config = Application.get_env(:mqtt_lens, :publish)
    fields = fields(page, config, :prepare, topic, payload)

    with {:ok, access, fields} <- identify(page, config, fields, deadline, fn -> :ok end),
         :ok <- checked(fields, fn -> permit(config, access, topic, payload) end) do
      {:ok, new_draft(topic, payload)}
    else
      {:refused, reason, fields} -> fields |> refuse(reason) |> report()
    end
  end

  @doc """
  Do all checks and send the draft. `draft` is the value that the page had (`nil`: none). The
  page must forget it before this call (P4.10).
  """
  @spec confirm(term(), term(), term()) :: :sent | :unknown | {:refused, reason()}
  def confirm(page, draft_id, draft) do
    deadline = Publisher.new_deadline()
    send_until = now() + @send_until_ms
    config = Application.get_env(:mqtt_lens, :publish)
    {topic, payload} = content(draft_id, draft)
    fields = fields(page, config, :confirm, topic, payload)
    draft_check = fn -> check_draft(draft_id, draft) end

    result =
      with {:ok, access, fields} <- identify(page, config, fields, deadline, draft_check),
           :ok <- checked(fields, fn -> ready(config, access, topic, payload, deadline) end) do
        send_message(fields, topic, payload, deadline, send_until)
      else
        {:refused, reason, fields} -> refuse(fields, reason)
      end

    report(result)
  end

  # --- checks 1 to 4 --------------------------------------------------------------------------

  # After check 4 the line has the user of the session (P6.2), before it that of the page.
  defp identify(page, config, fields, deadline, draft_check) do
    result =
      guarded(fn ->
        with %{current_user: %{sub: sub, roles: _}, session_ref: _, send_access: read} <- page,
             :ok <- user_limit(sub, deadline),
             :ok <- draft_check.(),
             :ok <- check_on(config) do
          read_session(read, deadline)
        else
          {:refused, reason} -> {:refused, reason}
          _page -> {:refused, :check_failed}
        end
      end)

    case result do
      {:ok, access} ->
        {:ok, access,
         %{fields | sub: access.sub, roles: access.roles, session_ref: access.session_ref}}

      {:refused, reason} ->
        {:refused, reason, fields}
    end
  end

  defp user_limit(sub, deadline) do
    case Limits.take_user(sub, remaining(deadline)) do
      :ok -> :ok
      :limited -> {:refused, :rate_limited}
      :no_answer -> {:refused, :check_failed}
    end
  end

  # An ID is a binary: nil and nil is no draft.
  defp own_draft?(id, %Draft{id: id, topic: _, payload: _, made_at: _}) when is_binary(id),
    do: true

  defp own_draft?(_id, _draft), do: false

  defp content(draft_id, draft) do
    if own_draft?(draft_id, draft), do: {draft.topic, draft.payload}, else: {nil, nil}
  end

  defp check_draft(draft_id, draft) do
    cond do
      not own_draft?(draft_id, draft) -> {:refused, :draft_missing}
      # A value that is no number raises here, thus it is check_failed.
      now() - draft.made_at > @draft_ms -> {:refused, :draft_expired}
      true -> :ok
    end
  end

  defp check_on(%{enabled: true}), do: :ok
  defp check_on(_config), do: {:refused, :sending_off}

  # The read has its own, longer time limit. A helper does it, and it is killed at the
  # deadline. The answer is the exit reason: a late one leaves no message.
  defp read_session(send_access, deadline) do
    {helper, ref} = spawn_monitor(fn -> exit({:shutdown, ask(send_access)}) end)

    receive do
      {:DOWN, ^ref, :process, ^helper, {:shutdown, answer}} -> answer
      {:DOWN, ^ref, :process, ^helper, _reason} -> {:refused, :check_failed}
    after
      remaining(deadline) ->
        Process.exit(helper, :kill)
        Process.demonitor(ref, [:flush])
        {:refused, :check_failed}
    end
  end

  # An uncaught error of the helper would be in a log, with its values.
  defp ask(send_access) do
    case send_access.() do
      {:ok, %{sub: _, roles: _, session_ref: _, publish_scope: _, send_window: _} = access} ->
        {:ok, access}

      {:error, _reason} ->
        {:refused, :session_ended}

      _other ->
        {:refused, :check_failed}
    end
  catch
    _kind, _reason -> {:refused, :check_failed}
  end

  # --- checks 5 to 9 --------------------------------------------------------------------------

  defp permit(config, access, topic, payload) do
    with :ok <- check_window(access.send_window),
         :ok <- check_topic(topic),
         :ok <- check_payload(payload, config.max_payload_bytes),
         :ok <- check_scope(access.publish_scope, topic) do
      check_allowed(config.allowed_topics, topic)
    end
  end

  defp ready(config, access, topic, payload, deadline) do
    with :ok <- permit(config, access, topic, payload),
         :ok <- total_limit(deadline) do
      check_connection()
    end
  end

  defp check_window({:open, ms}) when is_integer(ms) and ms > 0, do: :ok
  defp check_window(_window), do: {:refused, :window_closed}

  # P4.1. The topic is not trimmed or changed.
  defp check_topic(topic) do
    if is_binary(topic) and byte_size(topic) <= @max_topic_bytes and
         Topic.validate_topic(topic) == :ok and not String.starts_with?(topic, "$") and
         Display.sanitize(topic) == topic,
       do: :ok,
       else: {:refused, :topic_invalid}
  end

  # P4.2. In the term order a number is less than an atom: nil would be no limit.
  defp check_payload(payload, max) when is_integer(max) do
    cond do
      not (is_binary(payload) and String.valid?(payload)) -> {:refused, :check_failed}
      byte_size(payload) > max -> {:refused, :payload_too_large}
      true -> :ok
    end
  end

  defp check_scope(scope, topic) do
    if PublishScope.permits?(scope, topic), do: :ok, else: {:refused, :not_permitted}
  end

  defp check_allowed(filters, topic) do
    cond do
      not Enum.all?(filters, &is_binary/1) -> {:refused, :check_failed}
      Enum.any?(filters, &Topic.matches?(&1, topic)) -> :ok
      true -> {:refused, :topic_not_allowed}
    end
  end

  defp total_limit(deadline) do
    case Limits.take_total(remaining(deadline)) do
      :ok -> :ok
      :limited -> {:refused, :rate_limited_total}
      :no_answer -> {:refused, :check_failed}
    end
  end

  defp check_connection do
    case Publisher.status() do
      :connected -> :ok
      :not_connected -> {:refused, :not_connected}
    end
  end

  # A refusal keeps the values of the line.
  defp checked(fields, fun) do
    case guarded(fun) do
      :ok -> :ok
      {:refused, reason} -> {:refused, reason, fields}
    end
  end

  # P4.13. No detail: an error term can have the values of the event.
  defp guarded(fun) do
    fun.()
  catch
    _kind, _reason -> {:refused, :check_failed}
  end

  # --- checks 10 and 11, and the send ---------------------------------------------------------

  # P6.6: no publish_start line, no send.
  defp send_message(fields, topic, payload, deadline, send_until) do
    case Audit.publish_start(fields) do
      :ok ->
        opts = [timeout: remaining(send_until)]
        finish(fields, Publisher.publish(topic, payload, deadline, opts))

      {:error, :audit_failed} ->
        {:refused, :audit_failed}
    end
  end

  # P6.7: a refusal stays a refusal. A send with no result line is unknown.
  defp finish(fields, {:refused, reason}), do: refuse(fields, reason)

  defp finish(fields, result) do
    case write_result(fields, result, nil) do
      :ok -> result
      {:error, :audit_failed} -> :unknown
    end
  end

  defp refuse(fields, reason) do
    _written_or_logged = write_result(fields, :refused, reason)
    {:refused, reason}
  end

  defp write_result(fields, result, reason),
    do: Audit.publish_result(Map.merge(fields, %{result: result, reason: reason}))

  # The metrics count the result that the caller gets, after the audit line. The event has no
  # other value. :telemetry catches a handler that fails.
  defp report(result) do
    :telemetry.execute([:mqtt_lens, :publish, :request], %{count: 1}, %{result: kind(result)})
    result
  end

  defp kind({:refused, _reason}), do: :refused
  defp kind(result), do: result

  # --- values ---------------------------------------------------------------------------------

  # The values of the page, and nil where the page has none.
  defp fields(page, config, stage, topic, payload) do
    %{
      send_id: Audit.new_send_id(),
      sub: page_value(page, [:current_user, :sub]),
      roles: page_value(page, [:current_user, :roles]),
      session_ref: page_value(page, [:session_ref]),
      topic: topic,
      payload: if(is_binary(payload), do: payload),
      stage: stage,
      anonymous: match?(%{anonymous: true}, config)
    }
  end

  defp page_value(value, []), do: value
  defp page_value(%{} = map, [key | keys]), do: page_value(Map.get(map, key), keys)
  defp page_value(_value, _keys), do: nil

  defp new_draft(topic, payload) do
    id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    %Draft{id: id, topic: topic, payload: payload, made_at: now()}
  end

  defp remaining(until), do: max(until - now(), 0)

  defp now, do: System.monotonic_time(:millisecond)
end
