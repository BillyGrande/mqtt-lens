defmodule MqttLens.Auth.SessionsPublishTest do
  @moduledoc """
  The permission to send, the send window and `session_ref` in `MqttLens.Auth.Sessions`
  (ml-orl.6).

  Spec: features/publish.md, rules P1.7, P6.12, P7.1, P7.3, P7.4 and P7.5.

  Contract under test:

    * `create(attrs)` also takes two optional keys:
        * `:publish_scope`: a `MqttLens.Authz.PublishScope`. No key, or a different value,
          gives a permission that permits nothing.
        * `:send_window_ms`: the length of the send window in milliseconds, counted from the
          start of the session. No key, or a value that is not a positive integer, gives a
          closed window.
    * The session struct has the fields `publish_scope` and `session_ref`. No event and no
      activity changes the permission, the end of the window or `session_ref`.
    * `session_ref` is 16 lower-case hexadecimal digits: `:crypto.strong_rand_bytes(8)`.
      `create/1` always makes it. It ignores a `:session_ref` in the attrs.
    * `send_access(token)` reads the session again. It returns
      `{:ok, %{sub: _, roles: _, session_ref: _, publish_scope: _, send_window: window}}`,
      with only these keys. `window` is `{:open, left_ms}` with `left_ms > 0`, or `:closed`.
      A session that is deleted, expired or unknown gives `{:error, reason}`, as `lookup/1`.
      It is not an activity. A failed call exits with the atoms of `lookup/1`.
    * The window uses the clock of `Sessions` (`:clock`). The real clock is monotonic and can
      be negative.

  Not async: the process has a registered name.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role
  alias Phoenix.Socket.Broadcast

  @min 60_000
  @window 15 * @min
  @idle 30 * @min
  @topic "lab/test/a/set"

  setup do
    %{clock: start_test_sessions()}
  end

  defp role do
    {:ok, role} =
      Role.new(%{
        "name" => "lab-tester",
        "groups" => ["/testers"],
        "allow" => ["lab/test/#"],
        "deny" => [],
        "publish" => ["lab/test/+/set"]
      })

    role
  end

  defp publish_scope, do: PublishScope.compile([role()], ["/testers"])

  defp sender!(extra \\ %{}) do
    create_session!(Map.merge(%{publish_scope: publish_scope(), send_window_ms: @window}, extra))
  end

  defp access!(token) do
    assert {:ok, access} = Sessions.send_access(token)
    access
  end

  defp window(token), do: access!(token).send_window
  defp session_ref(token), do: access!(token).session_ref

  describe "P1.7: the permission is in the server-side session" do
    test "send_access/1 gives the permission of create/1" do
      access = access!(sender!())

      assert %PublishScope{} = access.publish_scope
      assert PublishScope.permits?(access.publish_scope, @topic)
      refute PublishScope.permits?(access.publish_scope, "lab/test/a/get")
      refute PublishScope.permits?(access.publish_scope, "other/test/a/set")
    end

    test "send_access/1 gives only the values of the send checks" do
      access = access!(sender!(%{roles: ["lab-tester", "viewer"]}))

      assert access |> Map.keys() |> Enum.sort() ==
               [:publish_scope, :roles, :send_window, :session_ref, :sub]

      assert access.sub == "user-1"
      assert access.roles == ["lab-tester", "viewer"]
    end

    test "lookup/1 gives the same permission and session_ref" do
      token = sender!()
      assert {:ok, session} = Sessions.lookup(token)

      assert session.publish_scope == access!(token).publish_scope
      assert session.session_ref == session_ref(token)
    end

    test "no permission in the attrs: the session permits nothing and the window is closed" do
      access = access!(create_session!())

      assert %PublishScope{} = access.publish_scope
      refute PublishScope.permits?(access.publish_scope, @topic)
      assert access.send_window == :closed
    end

    test "a value that is not a PublishScope permits nothing, and Sessions stays up" do
      pid = Process.whereis(Sessions)

      for bad <- [nil, true, Authz.compile([role()], ["/testers"]), ["lab/test/+/set"], %{}] do
        access = access!(sender!(%{publish_scope: bad}))
        assert %PublishScope{} = access.publish_scope
        refute PublishScope.permits?(access.publish_scope, @topic), inspect(bad)
      end

      assert Process.whereis(Sessions) == pid
    end

    test "each session keeps its own permission" do
      sender = sender!()
      reader = create_session!(%{sub: "user-2"})

      assert PublishScope.permits?(access!(sender).publish_scope, @topic)
      refute PublishScope.permits?(access!(reader).publish_scope, @topic)
    end
  end

  describe "P7.1: the send window" do
    test "starts with the session and ends after the time", %{clock: clock} do
      token = sender!()
      assert window(token) == {:open, @window}

      set_time(clock, t0() + 1)
      assert window(token) == {:open, @window - 1}

      set_time(clock, t0() + @window - 1)
      assert window(token) == {:open, 1}

      set_time(clock, t0() + @window)
      assert window(token) == :closed

      set_time(clock, t0() + @window + @min)
      assert window(token) == :closed
    end

    test "SECURITY: activity never makes it longer", %{clock: clock} do
      token = sender!()

      for t <- (t0() + @min)..(t0() + @window - @min)//@min do
        set_time(clock, t)
        assert :ok = Sessions.touch(token)
        assert {:ok, _} = Sessions.lookup(token)
        assert window(token) == {:open, t0() + @window - t}
      end

      set_time(clock, t0() + @window)
      assert :ok = Sessions.touch(token)
      assert window(token) == :closed
      assert :ok = Sessions.touch(token)
      assert window(token) == :closed
    end

    test "touch/1 changes only last_active_at", %{clock: clock} do
      token = sender!()
      assert {:ok, before} = Sessions.lookup(token)

      set_time(clock, t0() + 5 * @min)
      assert :ok = Sessions.touch(token)
      assert {:ok, later} = Sessions.lookup(token)

      assert later.last_active_at == t0() + 5 * @min
      assert Map.delete(later, :last_active_at) == Map.delete(before, :last_active_at)
    end

    test "a closed window does not end the session or change the permission", %{clock: clock} do
      token = sender!()
      set_time(clock, t0() + @window)

      assert window(token) == :closed
      assert PublishScope.permits?(access!(token).publish_scope, @topic)
      assert {:ok, _} = Sessions.lookup(token)
      assert :ok = Sessions.touch(token)
    end

    test "a new session has a new window, and the window of the other session stays",
         %{clock: clock} do
      first = sender!()
      set_time(clock, t0() + 10 * @min)
      second = sender!()

      assert window(first) == {:open, 5 * @min}
      assert window(second) == {:open, @window}

      set_time(clock, t0() + @window)
      assert window(first) == :closed
      assert window(second) == {:open, 10 * @min}
    end

    test "a value that is not a positive integer gives a closed window, and Sessions stays up" do
      pid = Process.whereis(Sessions)

      for bad <- [0, -1, nil, true, :infinity, 900_000.0, "900000", [900_000], %{}] do
        token = sender!(%{send_window_ms: bad})
        assert window(token) == :closed, "send_window_ms: #{inspect(bad)}"
      end

      assert Process.whereis(Sessions) == pid
    end

    test "a closed window is closed also when the clock is negative", %{clock: clock} do
      start = -576_460_000_000
      set_time(clock, start)

      assert window(create_session!()) == :closed
      assert window(sender!(%{send_window_ms: 0})) == :closed
      assert window(sender!(%{send_window_ms: nil})) == :closed

      token = sender!()
      assert window(token) == {:open, @window}
      set_time(clock, start + @window)
      assert window(token) == :closed
    end

    test "works with the default clock" do
      stop_supervised!(Sessions)
      start_supervised!({Sessions, []})

      assert {:open, left} = window(sender!())
      assert left in 1..@window
      assert window(create_session!()) == :closed
    end
  end

  describe "P7.3: a read of the window does not change it" do
    test "send_access/1 is not an activity", %{clock: clock} do
      token = sender!(%{send_window_ms: 60 * @min})

      set_time(clock, t0() + @idle - 1)
      assert window(token) == {:open, @idle + 1}
      assert {:ok, %{last_active_at: at}} = Sessions.lookup(token)
      assert at == t0()

      set_time(clock, t0() + @idle)
      assert {:error, _} = Sessions.send_access(token)
    end

    test "an open window at the first read can be closed at the second read", %{clock: clock} do
      token = sender!()
      set_time(clock, t0() + @window - 1)
      assert {:open, _} = window(token)
      set_time(clock, t0() + @window)
      assert window(token) == :closed
    end
  end

  describe "P7.4: no access token and no refresh token" do
    test "the session of a sender has none, also when the attrs have them" do
      token =
        sender!(%{access_token: "at-value-not-kept", refresh_token: "rt-value-not-kept"})

      assert {:ok, session} = Sessions.lookup(token)
      names = session |> Map.from_struct() |> Map.keys() |> Enum.map(&Atom.to_string/1)
      refute Enum.any?(names, &(&1 =~ "access_token" or &1 =~ "refresh"))

      state = :sys.get_state(Sessions)
      rows = :erlang.term_to_binary([:ets.tab2list(state.sessions), :ets.tab2list(state.by_sub)])
      assert :binary.match(rows, "at-value-not-kept") == :nomatch
      assert :binary.match(rows, "rt-value-not-kept") == :nomatch
    end

    test "send_access/1 gives no ID token and no socket ID" do
      token = sender!(%{id_token: "eyJ.id-token-not-for-the-page.sig"})
      bytes = token |> access!() |> :erlang.term_to_binary()

      assert :binary.match(bytes, "id-token-not-for-the-page") == :nomatch
      assert :binary.match(bytes, socket_id(token)) == :nomatch
      assert :binary.match(bytes, token) == :nomatch
    end
  end

  describe "P7.5: a session that is gone" do
    test "a deleted session gives an error at once, also with an open window" do
      token = sender!()
      other = sender!(%{sub: "user-2"})
      assert {:open, _} = window(token)

      assert :ok = Sessions.delete(token)
      assert {:error, _} = Sessions.send_access(token)
      assert {:open, _} = window(other)
    end

    test "a session that the limit of the user deleted gives an error", %{clock: clock} do
      [oldest | rest] =
        for i <- 1..6 do
          set_time(clock, t0() + i)
          sender!()
        end

      assert {:error, _} = Sessions.send_access(oldest)
      for token <- rest, do: assert({:open, _} = window(token))
    end

    test "an expired session gives an error, and it is deleted as in lookup/1",
         %{clock: clock} do
      token = sender!(%{send_window_ms: 60 * @min})
      :ok = Phoenix.PubSub.subscribe(MqttLens.PubSub, socket_id(token))

      set_time(clock, t0() + @idle)
      assert {:error, _} = Sessions.send_access(token)
      assert_receive %Broadcast{event: "disconnect"}

      set_time(clock, t0())
      assert {:error, _} = Sessions.send_access(token)
    end

    test "an unknown, empty or non-binary token gives an error" do
      _ = sender!()
      unknown = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      for bad <- [unknown, "", nil, 42, %{}] do
        assert {:error, _} = Sessions.send_access(bad)
      end
    end

    test "with no Sessions process the call exits with the atom of lookup/1" do
      token = sender!()
      stop_supervised!(Sessions)

      assert catch_exit(Sessions.send_access(token)) == :auth_sessions_noproc
    end

    test "the call message has no raw token" do
      token = sender!()
      pid = Process.whereis(Sessions)
      :erlang.trace(pid, true, [:receive])
      _ = access!(token)
      :erlang.trace(pid, false, [:receive])

      assert_receive {:trace, ^pid, :receive, {:"$gen_call", _from, request}}
      bytes = :erlang.term_to_binary(request)
      assert :binary.match(bytes, token) == :nomatch
      assert :binary.match(bytes, Base.url_decode64!(token, padding: false)) == :nomatch
    end
  end

  describe "P6.12: session_ref" do
    test "is 16 lower-case hexadecimal digits, new for each session" do
      refs =
        for i <- 1..100 do
          ref = session_ref(create_session!(%{sub: "user-#{i}"}))
          assert ref =~ ~r/\A[0-9a-f]{16}\z/
          ref
        end

      assert length(Enum.uniq(refs)) == 100
      refute session_ref(create_session!()) == session_ref(create_session!())
    end

    test "is there also with no permission to send, and does not change", %{clock: clock} do
      token = create_session!()
      ref = session_ref(token)

      set_time(clock, t0() + @min)
      assert :ok = Sessions.touch(token)
      assert session_ref(token) == ref
    end

    test "SECURITY: is a random value of its own, 8 bytes of :crypto.strong_rand_bytes/1" do
      {token, random} = with_random_trace(fn -> sender!() end)
      ref = session_ref(token)

      assert Base.decode16!(ref, case: :lower) in random
      assert Base.url_decode64!(token, padding: false) in random
    end

    test "SECURITY: is not a part of the token, of its hash or of the live_socket_id" do
      token = sender!()
      ref = session_ref(token)
      bytes = Base.url_decode64!(token, padding: false)
      hash = :crypto.hash(:sha256, token)
      inputs = [token, bytes, hash, Base.encode16(hash, case: :lower), socket_id(token)]

      refute token =~ ref
      refute socket_id(token) =~ ref

      for input <- inputs do
        refute Base.encode16(input, case: :lower) =~ ref

        for alg <- [:md5, :sha, :sha256, :sha384, :sha512, :sha3_256, :blake2b] do
          refute alg |> :crypto.hash(input) |> Base.encode16(case: :lower) =~ ref, "#{alg}"
        end
      end
    end

    test "SECURITY: gives no access" do
      token = sender!()
      ref = session_ref(token)

      for value <- [ref, Base.decode16!(ref, case: :lower), "sessions:" <> ref] do
        assert {:error, _} = Sessions.lookup(value)
        assert {:error, _} = Sessions.touch(value)
        assert {:error, _} = Sessions.send_access(value)
        _ = Sessions.delete(value)
      end

      assert {:open, _} = window(token)
    end

    test "a session_ref in the attrs has no effect" do
      given = "00000000000000ff"
      token = sender!(%{session_ref: given})

      assert session_ref(token) =~ ~r/\A[0-9a-f]{16}\z/
      refute session_ref(token) == given
    end
  end

  # Runs `fun` in a new process. Returns its result and all values that
  # :crypto.strong_rand_bytes/1 gave to this process and to Sessions.
  defp with_random_trace(fun) do
    mfa = {:crypto, :strong_rand_bytes, 1}
    server = Process.whereis(Sessions)
    test = self()

    caller =
      spawn_link(fn ->
        receive do: (:go -> send(test, {:result, fun.()}))
        receive do: (:stop -> :ok)
      end)

    1 = :erlang.trace_pattern(mfa, [{:_, [], [{:return_trace}]}], [])
    for pid <- [caller, server], do: :erlang.trace(pid, true, [:call])

    send(caller, :go)
    assert_receive {:result, result}, 2_000

    for pid <- [caller, server] do
      ref = :erlang.trace_delivered(pid)
      assert_receive {:trace_delivered, ^pid, ^ref}, 2_000
      :erlang.trace(pid, false, [:call])
    end

    :erlang.trace_pattern(mfa, false, [])
    send(caller, :stop)
    {result, returned(mfa)}
  end

  defp returned(mfa) do
    receive do
      {:trace, _pid, :return_from, ^mfa, value} -> [value | returned(mfa)]
      {:trace, _pid, :call, _call} -> returned(mfa)
    after
      0 -> []
    end
  end
end
