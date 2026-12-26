defmodule MqttLensWeb.LiveLimits do
  @moduledoc """
  The LiveView limits (features/web-security.md, "Request limits", T8).

  `MqttLensWeb.Auth.on_mount/4` calls `attach/3` for a connected socket, after the
  session check.

  ## Sockets

  A socket must get one slot of its session, one slot of its user (the `sub`, over
  all sessions) and one slot of the total. A slot is a key in a unique `Registry`,
  so two sockets can never hold the same slot. Thus sockets that mount at the same
  time cannot go above a limit. A socket that finds one limit full gives back the
  slots that it has. The `Registry` frees the slots when the LiveView process stops.

  A socket with no slot is not counted. It gets the assign `limit_reached: true`,
  and none of its events reaches `handle_event`. A LiveView must check this assign:
  it must not subscribe to the `Dispatcher` and must not read the `Store`.

  ## Events

  The event hook is attached in `on_mount`, before all other event hooks. Thus an
  ignored event does not reach a later hook or `handle_event`, and it writes no
  `authz_denied` line. Events above `events_per_second` in one 1 000 ms window are
  ignored. When each window in a row has such an excess for `excess_disconnect_ms`,
  the module logs `rate_limited` with the `sub` and stops the LiveView process. The
  client then connects again.

  ## Waiting events

  Before an event runs, the hook also reads the length of the mailbox of the process.
  With more than 100 waiting messages, the module logs `rate_limited` and stops the
  LiveView process in the same way. The event does not run. This applies to each
  event, also to an ignored one, and it does not use the clock. The count has all
  messages, so also the batches of the `Dispatcher`.

  LiveView runs no socket hook for the events of a `LiveComponent` (`phx-target`).
  A component needs its own limit.

  ## Config

  `config :mqtt_lens, MqttLensWeb.LiveLimits`, read at run time:
  `events_per_second` (20), `excess_disconnect_ms` (10 000), `sockets_per_session`
  (4), `sockets_per_user` (two times `sockets_per_session`, so 8), `sockets_total`
  (200) and `clock` (a function that gives the time in ms).
  """

  require Logger

  alias Phoenix.LiveView

  @registry MqttLensWeb.LiveLimits.Registry
  @state_key :mqtt_lens_live_limits
  @window_ms 1_000

  # The limit of the waiting messages of one LiveView. Not a config value.
  #
  # Range: a key that repeats sends about 30 events per second, so a normal user can
  # have some tens of events that wait behind slow ones. 100 is above this.
  #
  # Memory, for a pod with a limit of 1 GiB: a waiting event keeps its WebSocket
  # frame, at most 64 KiB (MqttLensWeb.Endpoint). 100 frames are 6.25 MiB, so
  # 18.75 MiB for 3 sockets of one session and 25 MiB for the 4 sockets that
  # `sockets_per_session` permits. More frames can arrive while one event runs. For
  # this, the heap limit of `TopicsLive` (64 MiB, the binaries count) is the limit
  # in bytes: 192 MiB for 3 sockets, 256 MiB for 4.
  #
  # One user, over all sessions: `sockets_per_user` permits 8 counted sockets, so
  # 50 MiB of waiting frames, and 8 x 64 MiB = 512 MiB with the heap limit. A socket
  # that is not counted has the same heap limit, but it is not in this number.
  @max_waiting 100

  @defaults %{
    events_per_second: 20,
    excess_disconnect_ms: 10_000,
    sockets_per_session: 4,
    sockets_total: 200
  }

  @doc "The number of counted sockets in total."
  @spec socket_count() :: non_neg_integer()
  def socket_count, do: count({:total, :_})

  @doc "The number of counted sockets of one `live_socket_id`."
  @spec socket_count(String.t()) :: non_neg_integer()
  def socket_count(live_socket_id), do: count({:session, live_socket_id, :_})

  @doc "Counts the socket of the calling LiveView and attaches the event limit."
  @spec attach(LiveView.Socket.t(), String.t(), String.t()) :: LiveView.Socket.t()
  def attach(socket, live_socket_id, sub) do
    limited? = claim_socket(live_socket_id, sub) == :full

    socket =
      if limited?,
        do: Phoenix.Component.assign(socket, :limit_reached, true),
        else: socket

    LiveView.attach_hook(socket, @state_key, :handle_event, fn _event, _params, socket ->
      limit_event(socket, sub, limited?)
    end)
  end

  defp count(key),
    do: Registry.count_select(@registry, [{{key, :_, :_}, [], [true]}])

  # The order is session, user, total: a socket over the limit of its session or of
  # its user never holds a total slot, also for a short time.
  defp claim_socket(live_socket_id, sub) do
    per_session = option(:sockets_per_session)
    per_user = option(:sockets_per_user) || 2 * per_session

    claim_slots(
      [
        {&{:session, live_socket_id, &1}, per_session},
        {&{:user, sub, &1}, per_user},
        {&{:total, &1}, option(:sockets_total)}
      ],
      []
    )
  end

  # A refused LiveView continues to run, so it must give back its slots itself.
  defp claim_slots([], _held), do: :ok

  defp claim_slots([{key_fun, limit} | rest], held) do
    case claim_slot(key_fun, limit) do
      {:ok, key} ->
        claim_slots(rest, [key | held])

      :full ->
        Enum.each(held, &Registry.unregister(@registry, &1))
        :full
    end
  end

  # `Registry.register/3` is atomic for a unique key: only one process gets a slot.
  defp claim_slot(key_fun, limit) do
    Enum.find_value(1..limit//1, :full, fn slot ->
      key = key_fun.(slot)

      case Registry.register(@registry, key, nil) do
        {:ok, _owner} -> {:ok, key}
        {:error, {:already_registered, _pid}} -> nil
      end
    end)
  end

  # An event within the limit continues, except on a socket over the socket limit.
  defp limit_event(socket, sub, limited?) do
    if waiting_messages() > @max_waiting, do: stop(sub)

    now = now()
    window = window(socket.private[@state_key], now)
    window = %{window | count: window.count + 1}

    if window.count <= option(:events_per_second) do
      verdict = if limited?, do: :halt, else: :cont
      {verdict, LiveView.put_private(socket, @state_key, window)}
    else
      {:halt, LiveView.put_private(socket, @state_key, excess(window, now, sub))}
    end
  end

  defp waiting_messages do
    {:message_queue_len, length} = Process.info(self(), :message_queue_len)
    length
  end

  # `excess_since` is the time of the first excess of the windows in a row.
  defp window(nil, now), do: new_window(now, nil)

  defp window(%{start: start} = window, now) when now - start < @window_ms, do: window

  # The excess goes on only if this window had one and no empty window follows it.
  defp window(%{excess?: true, start: start, excess_since: since}, now)
       when now - start < 2 * @window_ms,
       do: new_window(now, since)

  defp window(_window, now), do: new_window(now, nil)

  defp new_window(now, excess_since),
    do: %{start: now, count: 0, excess?: false, excess_since: excess_since}

  defp excess(window, now, sub) do
    since = window.excess_since || now

    if now - since >= option(:excess_disconnect_ms), do: stop(sub)

    %{window | excess?: true, excess_since: since}
  end

  # The console format does not print the metadata, so the text has the `sub` too.
  # A shutdown exit writes no crash report, and the client connects again.
  @spec stop(String.t()) :: no_return()
  defp stop(sub) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.warning("rate_limited sub=#{inspect(sub)} limit=live_events",
      event: :rate_limited,
      sub: sub
    )

    exit({:shutdown, :rate_limited})
  end

  defp now do
    clock = option(:clock) || fn -> System.monotonic_time(:millisecond) end
    clock.()
  end

  defp option(key) do
    :mqtt_lens
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, @defaults[key])
  end
end
