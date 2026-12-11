defmodule MqttLens.Auth.SessionsTest do
  @moduledoc """
  Tests of `MqttLens.Auth.Sessions` (ml-afc.5, criteria 1-5, 7, 8, 9).

  Specs: features/sessions.md ("Sessions", "Socket lifetime (T12)"),
  architecture/supervision-tree.md ("Supervision tree"),
  architecture/threat-model.md (T11, T12).

  The stricter and changed tests of round 2 come from the architect answers
  4 and 5 and the owner decision of 2026-12-11 on concern 3 (comments on
  ml-afc.5; spec rules on task/ml-afc.5-specs).

  Contract under test:

    * `Sessions.start_link/1` takes these options. A missing option has the
      spec value:
        * `:clock`: a 0-arity function that returns the time in milliseconds
          (an integer). The tests inject a clock, so they do not sleep.
        * `:idle_timeout_ms` (default 30 min), `:absolute_timeout_ms`
          (default 8 h).
        * `:max_per_sub` (default 5), `:max_sessions` (default 10 000).
        * `:sweep_interval_ms` (default 60 000).
      The GenServer state is a map or struct with the key
      `:sweep_interval_ms` (architect answer 4).
      The process has the registered name `MqttLens.Auth.Sessions`. The tests
      stop the child of the application supervisor (if it exists), start
      their own process with `start_supervised/1`, and restart the
      application child at the end.
    * `create(attrs)` takes a map with `sub`, `email`, `name`, `roles`,
      `scope` and `id_token`. It returns `{:ok, token}` or `{:error, :full}`.
      The total check comes before the per-sub eviction: when the total is
      full, create deletes nothing, also when expired sessions are in the
      table and when the sub has `max_per_sub` sessions (answer 5a).
      The token is 256 bit: 32 bytes, or the URL-safe Base64 text of
      32 bytes. The ETS key is `:crypto.hash(:sha256, token)`.
    * `lookup(token)` returns `{:ok, session}` or `{:error, reason}`. It does
      not change the last activity.
    * `touch(token)` returns `:ok` for a valid session. For an expired
      session it does the same as `lookup/1`: it deletes the session,
      broadcasts "disconnect" and returns `{:error, reason}` (answer 5c).
      For an unknown or bad token it returns `{:error, reason}`.
    * `live_socket_id` is `"sessions:"` and the 64 lowercase hex characters
      of SHA-256(token) (answer 5b).
    * `delete(token)` returns `:ok`, also for an unknown token.
    * A session is a struct. `created_at` and `last_active_at` are values of
      the injected clock.
    * A deletion broadcasts `%Phoenix.Socket.Broadcast{event: "disconnect"}`
      on the `live_socket_id` of the session on `MqttLens.PubSub`, the
      PubSub of `MqttLensWeb.Endpoint` (as `MqttLensWeb.Endpoint.broadcast/3`
      does). `Auth.Sessions` deletes the ETS row first, then broadcasts. If
      the broadcast fails (`Phoenix.PubSub` is not running), the process does
      not stop and logs one fixed event with no token, token hash or
      `live_socket_id` (owner decision 2026-12-11).
    * Tests read the ETS tables of the process inside the process
      (`:sys.replace_state/2`), so they work for `:protected` and
      `:private` tables.

  The tests are not async: the process has a registered name.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MqttLens.Auth.Sessions
  alias MqttLens.Authz.Scope
  alias Phoenix.Socket.Broadcast

  @t0 1_000_000_000
  @min 60_000
  @idle 30 * @min
  @absolute 8 * 60 * @min
  @id_token "eyJ.test-id-token-value-do-not-show.sig"

  # --- helpers --------------------------------------------------------------

  setup do
    case Supervisor.terminate_child(MqttLens.Supervisor, Sessions) do
      :ok ->
        on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, Sessions) end)

      {:error, :not_found} ->
        :ok
    end

    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @t0)
    %{clock: clock}
  end

  defp start_sessions(clock, opts \\ []) do
    opts = Keyword.put_new(opts, :clock, fn -> :atomics.get(clock, 1) end)
    start_supervised!({Sessions, opts})
  end

  defp set_time(clock, t), do: :atomics.put(clock, 1, t)

  defp attrs(sub, extra \\ %{}) do
    Map.merge(
      %{
        sub: sub,
        email: "#{sub}@example.org",
        name: "User #{sub}",
        roles: ["viewer"],
        scope: %Scope{roles: ["viewer"]},
        id_token: @id_token
      },
      extra
    )
  end

  defp create!(sub) do
    assert {:ok, token} = Sessions.create(attrs(sub))
    token
  end

  defp token_bytes(token) when byte_size(token) == 32, do: token

  defp token_bytes(token) do
    {:ok, bytes} = Base.url_decode64(token, padding: false)
    bytes
  end

  defp token_hash(token), do: :crypto.hash(:sha256, token)

  defp socket_id(token), do: "sessions:" <> Base.encode16(token_hash(token), case: :lower)

  defp subscribe(token) do
    id = socket_id(token)
    :ok = Phoenix.PubSub.subscribe(MqttLens.PubSub, id)
    id
  end

  defp owned_tables(pid) do
    Enum.filter(:ets.all(), fn tab -> :ets.info(tab, :owner) == pid end)
  end

  # Reads all ETS tables of `pid` inside `pid`.
  defp dump_tables(pid) do
    me = self()
    tabs = owned_tables(pid)

    :sys.replace_state(pid, fn state ->
      send(me, {:dump, Enum.map(tabs, &:ets.tab2list/1)})
      state
    end)

    assert_receive {:dump, rows}
    rows
  end

  # All rows of all ETS tables that this process can read.
  defp readable_rows do
    Enum.flat_map(:ets.all(), fn tab ->
      try do
        :ets.tab2list(tab)
      rescue
        ArgumentError -> []
      end
    end)
  end

  defp contains?(term, bytes) do
    :binary.match(:erlang.term_to_binary(term), bytes) != :nomatch
  end

  defp token_forms(token) do
    bytes = token_bytes(token)
    [token, bytes, Base.url_encode64(bytes, padding: false), Base.encode16(bytes, case: :lower)]
  end

  # Waits until the process has received and handled one more message that
  # is not a :sys message (the sweep timer), with no sleep.
  defp await_sweep(pid) do
    :erlang.trace(pid, true, [:receive])
    wait_receive(pid)
    :erlang.trace(pid, false, [:receive])
    _ = :sys.get_state(pid)
    flush_traces(pid)
  end

  defp wait_receive(pid) do
    receive do
      {:trace, ^pid, :receive, {:system, _, _}} -> wait_receive(pid)
      {:trace, ^pid, :receive, _msg} -> :ok
    after
      2_000 -> flunk("the sweeper sent no message to the process")
    end
  end

  defp flush_traces(pid) do
    receive do
      {:trace, ^pid, _, _} -> flush_traces(pid)
    after
      0 -> :ok
    end
  end

  # --- criterion 1: token and ETS key ---------------------------------------

  describe "create/1 token (criterion 1)" do
    test "the token is 256 bit and each token is new", %{clock: clock} do
      start_sessions(clock)

      tokens = for i <- 1..50, do: create!("user-#{i}")

      Enum.each(tokens, fn token -> assert byte_size(token_bytes(token)) == 32 end)
      assert length(Enum.uniq(tokens)) == 50
    end

    test "the ETS key is SHA-256(token)", %{clock: clock} do
      pid = start_sessions(clock)
      token = create!("alice")

      keys =
        pid
        |> dump_tables()
        |> List.flatten()
        |> Enum.map(&elem(&1, 0))

      assert token_hash(token) in keys
    end

    test "the token is in no ETS table", %{clock: clock} do
      pid = start_sessions(clock)
      tokens = for sub <- ["alice", "bob", "carol"], do: create!(sub)
      own = dump_tables(pid)
      other = readable_rows()

      for token <- tokens, form <- token_forms(token) do
        refute contains?(own, form), "a session table contains the token"
        refute contains?(other, form), "an ETS table contains the token"
      end
    end
  end

  # --- criterion 2: session content -----------------------------------------

  describe "session content (criterion 2)" do
    test "the session holds the fields of the spec", %{clock: clock} do
      start_sessions(clock)
      a = attrs("alice")
      assert {:ok, token} = Sessions.create(a)
      assert {:ok, session} = Sessions.lookup(token)

      assert is_struct(session)
      assert session.sub == a.sub
      assert session.email == a.email
      assert session.name == a.name
      assert session.roles == a.roles
      assert session.scope == a.scope
      assert session.id_token == a.id_token
      assert session.created_at == @t0
      assert session.last_active_at == @t0
      assert session.live_socket_id == socket_id(token)
    end

    test "live_socket_id is sessions: and 64 lowercase hex characters (answer 5b)",
         %{clock: clock} do
      start_sessions(clock)

      for i <- 1..20 do
        token = create!("user-#{i}")
        assert {:ok, session} = Sessions.lookup(token)
        assert session.live_socket_id =~ ~r/\Asessions:[0-9a-f]{64}\z/
        assert session.live_socket_id == socket_id(token)
      end
    end

    test "the session has no access token and no refresh token field", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")
      assert {:ok, session} = Sessions.lookup(token)

      names = session |> Map.from_struct() |> Map.keys() |> Enum.map(&Atom.to_string/1)

      refute Enum.any?(names, &String.contains?(&1, "access")), inspect(names)
      refute Enum.any?(names, &String.contains?(&1, "refresh")), inspect(names)
    end

    test "an access token or refresh token in the attrs is not kept", %{clock: clock} do
      pid = start_sessions(clock)

      extra = %{access_token: "at-value-not-kept", refresh_token: "rt-value-not-kept"}

      case Sessions.create(attrs("alice", extra)) do
        {:ok, token} ->
          assert {:ok, session} = Sessions.lookup(token)
          refute contains?(session, "at-value-not-kept")
          refute contains?(session, "rt-value-not-kept")

        {:error, _} ->
          :ok
      end

      rows = dump_tables(pid)
      refute contains?(rows, "at-value-not-kept")
      refute contains?(rows, "rt-value-not-kept")
    end

    test "inspect/1 of a session shows neither the id_token nor the token", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")
      assert {:ok, session} = Sessions.lookup(token)

      text = inspect(session, limit: :infinity, printable_limit: :infinity)

      refute text =~ @id_token
      refute text =~ "test-id-token-value"

      for form <- token_forms(token) do
        refute text =~ form
        refute text =~ inspect(form)
      end
    end
  end

  # --- criterion 3: timeouts ------------------------------------------------

  describe "lookup/1 and touch/1 timeouts (criterion 3)" do
    test "idle time just under 30 min is valid", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")

      set_time(clock, @t0 + @idle - 1)
      assert {:ok, _} = Sessions.lookup(token)
    end

    test "idle time of 30 min deletes the session", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")

      set_time(clock, @t0 + @idle)
      assert {:error, _} = Sessions.lookup(token)

      # Deleted, not only refused: it is gone also at an earlier time.
      set_time(clock, @t0)
      assert {:error, _} = Sessions.lookup(token)
    end

    test "lookup/1 does not change the last activity", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")

      set_time(clock, @t0 + 20 * @min)
      assert {:ok, %{last_active_at: @t0}} = Sessions.lookup(token)

      set_time(clock, @t0 + @idle)
      assert {:error, _} = Sessions.lookup(token)
    end

    test "touch/1 updates the last activity", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")
      t1 = @t0 + 20 * @min

      set_time(clock, t1)
      assert :ok = Sessions.touch(token)
      assert {:ok, %{last_active_at: ^t1, created_at: @t0}} = Sessions.lookup(token)

      set_time(clock, t1 + @idle - 1)
      assert {:ok, _} = Sessions.lookup(token)

      set_time(clock, t1 + @idle)
      assert {:error, _} = Sessions.lookup(token)
    end

    test "age just under 8 h is valid, age of 8 h deletes the session", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")

      # Keep the session active, so only the absolute timeout applies.
      for t <- (@t0 + 20 * @min)..(@t0 + @absolute - @min)//(20 * @min) do
        set_time(clock, t)
        assert :ok = Sessions.touch(token)
      end

      set_time(clock, @t0 + @absolute - @min)
      assert :ok = Sessions.touch(token)

      set_time(clock, @t0 + @absolute - 1)
      assert {:ok, _} = Sessions.lookup(token)

      set_time(clock, @t0 + @absolute)
      assert {:error, _} = Sessions.lookup(token)

      set_time(clock, @t0 + @absolute - 1)
      assert {:error, _} = Sessions.lookup(token)
    end

    test "touch/1 does not make an idle-expired session valid again", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")

      set_time(clock, @t0 + @idle)
      _ = Sessions.touch(token)
      assert {:error, _} = Sessions.lookup(token)
    end

    test "touch/1 at the idle edge deletes the session and broadcasts (answer 5c)",
         %{clock: clock} do
      pid = start_sessions(clock)
      token = create!("alice")
      other = create!("bob")
      id = subscribe(token)

      set_time(clock, @t0 + @idle)
      assert {:error, _} = Sessions.touch(token)

      assert_receive %Broadcast{topic: ^id, event: "disconnect"}
      # The row is gone, so last_active_at did not change to the touch time.
      refute contains?(dump_tables(pid), token_hash(token))
      assert contains?(dump_tables(pid), token_hash(other))

      # Deleted, not only refused: it is gone also at an earlier time.
      set_time(clock, @t0)
      assert {:error, _} = Sessions.lookup(token)
    end

    test "touch/1 at the absolute edge deletes the session and broadcasts (answer 5c)",
         %{clock: clock} do
      pid = start_sessions(clock)
      token = create!("alice")
      id = subscribe(token)

      for t <- (@t0 + 20 * @min)..(@t0 + @absolute - @min)//(20 * @min) do
        set_time(clock, t)
        assert :ok = Sessions.touch(token)
      end

      t_last = @t0 + @absolute - @min
      set_time(clock, t_last)
      assert :ok = Sessions.touch(token)

      set_time(clock, @t0 + @absolute)
      assert {:error, _} = Sessions.touch(token)
      assert_receive %Broadcast{topic: ^id, event: "disconnect"}
      refute contains?(dump_tables(pid), token_hash(token))

      # A touch of an expired session never changes last_active_at: at an
      # earlier time the session is gone, not valid with a new activity.
      set_time(clock, t_last)
      assert {:error, _} = Sessions.lookup(token)
      assert {:error, _} = Sessions.touch(token)
    end

    test "small timeouts from the start options apply", %{clock: clock} do
      start_sessions(clock, idle_timeout_ms: 100, absolute_timeout_ms: 250)
      token = create!("alice")

      set_time(clock, @t0 + 99)
      assert {:ok, _} = Sessions.lookup(token)
      assert :ok = Sessions.touch(token)

      set_time(clock, @t0 + 198)
      assert :ok = Sessions.touch(token)

      set_time(clock, @t0 + 249)
      assert {:ok, _} = Sessions.lookup(token)

      set_time(clock, @t0 + 250)
      assert {:error, _} = Sessions.lookup(token)
    end

    test "an unknown, empty or non-binary token is refused", %{clock: clock} do
      start_sessions(clock)
      _ = create!("alice")

      unknown = :crypto.strong_rand_bytes(32)

      for bad <- [unknown, Base.url_encode64(unknown, padding: false), "", nil, 42, %{}] do
        assert {:error, _} = Sessions.lookup(bad)
        assert {:error, _} = Sessions.touch(bad)
      end
    end
  end

  # --- criterion 4: limits --------------------------------------------------

  describe "limits (criterion 4)" do
    test "the default per-sub limit is 5: a 6th create deletes the oldest", %{clock: clock} do
      start_sessions(clock)

      tokens =
        for i <- 0..4 do
          set_time(clock, @t0 + i)
          create!("alice")
        end

      Enum.each(tokens, fn t -> assert {:ok, _} = Sessions.lookup(t) end)

      set_time(clock, @t0 + 5)
      sixth = create!("alice")

      [oldest | rest] = tokens
      assert {:error, _} = Sessions.lookup(oldest)
      Enum.each([sixth | rest], fn t -> assert {:ok, _} = Sessions.lookup(t) end)
    end

    test "the per-sub limit deletes the oldest session of that sub only", %{clock: clock} do
      start_sessions(clock, max_per_sub: 2)

      a1 = create!("alice")
      set_time(clock, @t0 + 1)
      b1 = create!("bob")
      set_time(clock, @t0 + 2)
      a2 = create!("alice")

      # a1 is the oldest also when it is the most recently active.
      set_time(clock, @t0 + 3)
      assert :ok = Sessions.touch(a1)

      set_time(clock, @t0 + 4)
      a3 = create!("alice")

      assert {:error, _} = Sessions.lookup(a1)
      assert {:ok, _} = Sessions.lookup(a2)
      assert {:ok, _} = Sessions.lookup(a3)
      assert {:ok, _} = Sessions.lookup(b1)
    end

    test "the default total limit is 10 000: then create returns {:error, :full}",
         %{clock: clock} do
      start_sessions(clock)

      tokens = for i <- 1..10_000, do: create!("user-#{i}")

      assert {:error, :full} = Sessions.create(attrs("late-user"))
      assert {:ok, _} = Sessions.lookup(hd(tokens))
      assert {:ok, _} = Sessions.lookup(List.last(tokens))
    end

    test "when full, create deletes no other session and broadcasts nothing",
         %{clock: clock} do
      start_sessions(clock, max_sessions: 3)

      tokens = for sub <- ["alice", "bob", "carol"], do: create!(sub)
      Enum.each(tokens, &subscribe/1)

      assert {:error, :full} = Sessions.create(attrs("dave"))
      # Also for a sub that has a session already.
      assert {:error, :full} = Sessions.create(attrs("alice"))

      Enum.each(tokens, fn t -> assert {:ok, _} = Sessions.lookup(t) end)
      refute_received %Broadcast{event: "disconnect"}
    end

    test "when full with expired sessions, create returns {:error, :full} (answer 5a)",
         %{clock: clock} do
      pid = start_sessions(clock, max_sessions: 3)

      tokens = for sub <- ["alice", "bob", "carol"], do: create!(sub)
      Enum.each(tokens, &subscribe/1)

      # All three are expired, but no lookup, touch or sweep removed them.
      set_time(clock, @t0 + @idle)
      assert {:error, :full} = Sessions.create(attrs("dave"))
      assert {:error, :full} = Sessions.create(attrs("alice"))

      rows = dump_tables(pid)
      Enum.each(tokens, fn t -> assert contains?(rows, token_hash(t)) end)
      refute_received %Broadcast{event: "disconnect"}
    end

    test "when full and the sub is at its maximum, create deletes nothing (answer 5a)",
         %{clock: clock} do
      pid = start_sessions(clock, max_sessions: 3, max_per_sub: 2)

      a1 = create!("alice")
      set_time(clock, @t0 + 1)
      a2 = create!("alice")
      set_time(clock, @t0 + 2)
      b1 = create!("bob")
      tokens = [a1, a2, b1]
      Enum.each(tokens, &subscribe/1)

      set_time(clock, @t0 + 3)
      assert {:error, :full} = Sessions.create(attrs("alice"))

      rows = dump_tables(pid)
      Enum.each(tokens, fn t -> assert contains?(rows, token_hash(t)) end)
      Enum.each(tokens, fn t -> assert {:ok, _} = Sessions.lookup(t) end)
      refute_received %Broadcast{event: "disconnect"}
    end

    test "after a delete, create works again", %{clock: clock} do
      start_sessions(clock, max_sessions: 2)

      a = create!("alice")
      _ = create!("bob")
      assert {:error, :full} = Sessions.create(attrs("carol"))

      assert :ok = Sessions.delete(a)
      assert {:ok, _} = Sessions.create(attrs("carol"))
    end
  end

  # --- criterion 5: disconnect broadcast ------------------------------------

  describe "disconnect broadcast (criterion 5)" do
    test "delete/1 deletes the session and broadcasts disconnect", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")
      other = create!("bob")
      id = subscribe(token)

      assert :ok = Sessions.delete(token)

      assert_receive %Broadcast{topic: ^id, event: "disconnect"}
      assert {:error, _} = Sessions.lookup(token)
      assert {:ok, _} = Sessions.lookup(other)
    end

    test "delete/1 of an unknown token returns :ok", %{clock: clock} do
      start_sessions(clock)
      assert :ok = Sessions.delete(:crypto.strong_rand_bytes(32))
    end

    test "the per-sub limit broadcasts disconnect for the deleted session",
         %{clock: clock} do
      start_sessions(clock, max_per_sub: 1)
      first = create!("alice")
      id = subscribe(first)

      set_time(clock, @t0 + 1)
      second = create!("alice")
      second_id = subscribe(second)

      assert_receive %Broadcast{topic: ^id, event: "disconnect"}
      refute_received %Broadcast{topic: ^second_id}
    end

    test "expiry in lookup/1 broadcasts disconnect", %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")
      id = subscribe(token)

      set_time(clock, @t0 + @idle)
      assert {:error, _} = Sessions.lookup(token)

      assert_receive %Broadcast{topic: ^id, event: "disconnect"}
    end

    test "the broadcast is the message of MqttLensWeb.Endpoint.broadcast/3",
         %{clock: clock} do
      start_sessions(clock)
      token = create!("alice")
      id = subscribe(token)

      assert :ok = Sessions.delete(token)
      assert_receive %Broadcast{topic: ^id, event: "disconnect"} = got

      :ok = MqttLensWeb.Endpoint.broadcast(id, "disconnect", %{})
      assert_receive %Broadcast{topic: ^id, event: "disconnect"} = expected
      assert got == expected
    end
  end

  # --- owner decision 2026-12-11: failed broadcast ---------------------------

  describe "failed broadcast (owner decision 2026-12-11)" do
    setup do
      # The event can have any level, so the test lets each level through.
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)
      :ok
    end

    test "delete/1 deletes the row, Sessions does not stop, one fixed event is logged",
         %{clock: clock} do
      pid = start_sessions(clock)
      a = create!("alice")
      b = create!("bob")
      c = create!("carol")
      stop_pubsub()

      log_a = capture_log(fn -> assert :ok = Sessions.delete(a) end)
      log_b = capture_log(fn -> assert :ok = Sessions.delete(b) end)

      assert Process.alive?(pid)
      assert Process.whereis(Sessions) == pid

      rows = dump_tables(pid)
      refute contains?(rows, token_hash(a))
      refute contains?(rows, token_hash(b))
      assert {:error, _} = Sessions.lookup(a)
      assert {:error, _} = Sessions.lookup(b)
      assert {:ok, _} = Sessions.lookup(c)

      assert events(log_a) == 1, "expected one log event, got: #{inspect(log_a)}"
      assert events(log_b) == 1, "expected one log event, got: #{inspect(log_b)}"
      assert normalize(log_a) == normalize(log_b), "the log event is not fixed"

      for log <- [log_a, log_b], token <- [a, b] do
        refute_secrets(log, token)
      end
    end

    test "expiry, touch, the per-sub limit and the sweeper do not stop Sessions",
         %{clock: clock} do
      pid = start_sessions(clock, max_per_sub: 1, sweep_interval_ms: 10)
      looked = create!("alice")
      touched = create!("bob")
      evicted = create!("carol")
      swept = create!("dave")
      stop_pubsub()

      log =
        capture_log(fn ->
          # The per-sub limit deletes "evicted" (not expired yet).
          set_time(clock, @t0 + @idle - 1)
          assert {:ok, kept} = Sessions.create(attrs("carol"))

          set_time(clock, @t0 + @idle)
          assert {:error, _} = Sessions.lookup(looked)
          assert {:error, _} = Sessions.touch(touched)
          assert {:ok, _} = Sessions.lookup(kept)

          await_sweep(pid)
          assert Process.alive?(pid)
          assert Process.whereis(Sessions) == pid
          refute contains?(dump_tables(pid), token_hash(swept))
        end)

      rows = dump_tables(pid)

      for token <- [looked, touched, evicted, swept] do
        refute contains?(rows, token_hash(token))
        refute_secrets(log, token)
      end

      assert events(log) >= 1
    end
  end

  # Stops the PubSub child of the application supervisor and restarts it at
  # the end of the test.
  defp stop_pubsub do
    assert :ok = Supervisor.terminate_child(MqttLens.Supervisor, Phoenix.PubSub.Supervisor)
    on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, Phoenix.PubSub.Supervisor) end)
    assert Process.whereis(MqttLens.PubSub) == nil
  end

  defp secret_forms(token) do
    hash = token_hash(token)

    token_forms(token) ++
      [
        hash,
        Base.encode16(hash, case: :lower),
        Base.encode16(hash, case: :upper),
        Base.encode64(hash),
        Base.url_encode64(hash, padding: false),
        socket_id(token)
      ]
  end

  defp refute_secrets(log, token) do
    for form <- secret_forms(token) do
      refute String.contains?(log, form), "the log contains the token, hash or socket ID"
      refute String.contains?(log, inspect(form)), "the log contains the token or hash"
    end
  end

  # The log without the time stamp at the start of each line.
  defp normalize(log), do: String.replace(log, ~r/^\d{2}:\d{2}:\d{2}\.\d{3} /m, "")

  defp events(log) do
    ~r/\[(debug|info|notice|warning|error|critical|alert|emergency)\]/
    |> Regex.scan(log)
    |> length()
  end

  # --- criterion 7: sweeper -------------------------------------------------

  describe "sweeper (criterion 7)" do
    test "the sweeper deletes expired sessions and keeps valid ones", %{clock: clock} do
      pid = start_sessions(clock, sweep_interval_ms: 10)

      idle = create!("alice")
      set_time(clock, @t0 + 20 * @min)
      valid = create!("bob")
      idle_id = subscribe(idle)
      valid_id = subscribe(valid)

      set_time(clock, @t0 + @idle)
      assert_receive %Broadcast{topic: ^idle_id, event: "disconnect"}, 2_000

      await_sweep(pid)
      refute contains?(dump_tables(pid), token_hash(idle))
      assert contains?(dump_tables(pid), token_hash(valid))
      refute_received %Broadcast{topic: ^valid_id}

      # Deleted, not only refused: it is gone also at an earlier time.
      set_time(clock, @t0 + 20 * @min)
      assert {:error, _} = Sessions.lookup(idle)
      assert {:ok, _} = Sessions.lookup(valid)
    end

    test "the sweeper deletes sessions at the absolute timeout", %{clock: clock} do
      pid = start_sessions(clock, sweep_interval_ms: 10)
      token = create!("alice")
      id = subscribe(token)

      for t <- (@t0 + 20 * @min)..(@t0 + @absolute - @min)//(20 * @min) do
        set_time(clock, t)
        assert :ok = Sessions.touch(token)
      end

      set_time(clock, @t0 + @absolute)
      assert_receive %Broadcast{topic: ^id, event: "disconnect"}, 2_000

      await_sweep(pid)
      refute contains?(dump_tables(pid), token_hash(token))
    end

    test "with no option, the sweep interval is 60 000 ms (answer 4)" do
      pid = start_supervised!({Sessions, []})
      state = :sys.get_state(pid)

      assert is_map(state), "the state is not a map or struct: #{inspect(state)}"
      assert Map.fetch(state, :sweep_interval_ms) == {:ok, 60_000}
    end

    test "the sweeper runs again after each interval", %{clock: clock} do
      pid = start_sessions(clock, sweep_interval_ms: 10)

      first = create!("alice")
      first_id = subscribe(first)
      set_time(clock, @t0 + @idle)
      assert_receive %Broadcast{topic: ^first_id, event: "disconnect"}, 2_000

      second = create!("bob")
      second_id = subscribe(second)
      set_time(clock, @t0 + 2 * @idle)
      assert_receive %Broadcast{topic: ^second_id, event: "disconnect"}, 2_000

      await_sweep(pid)
      refute contains?(dump_tables(pid), token_hash(second))
    end
  end

  # --- criterion 8: table protection ----------------------------------------

  describe "ETS tables (criterion 8)" do
    test "the tables are :protected or :private and owned by the process",
         %{clock: clock} do
      pid = start_sessions(clock)
      _ = create!("alice")

      tabs = owned_tables(pid)
      assert tabs != [], "the Sessions process owns no ETS table"

      for tab <- tabs do
        assert :ets.info(tab, :protection) in [:protected, :private]
        assert :ets.info(tab, :heir) == :none
      end
    end

    test "no other process can write the tables", %{clock: clock} do
      pid = start_sessions(clock)
      token = create!("alice")

      for tab <- owned_tables(pid) do
        assert_raise ArgumentError, fn -> :ets.insert(tab, {token_hash(token), :forged}) end
        assert_raise ArgumentError, fn -> :ets.delete(tab, token_hash(token)) end
        assert_raise ArgumentError, fn -> :ets.delete_all_objects(tab) end
        assert_raise ArgumentError, fn -> :ets.delete(tab) end
      end

      assert {:ok, _} = Sessions.lookup(token)
    end
  end

  # --- criterion 9: supervision tree ----------------------------------------

  describe "application supervisor (criterion 9)" do
    test "the order is PubSub, Sessions, Flows, then the endpoint (owner 2026-12-11)" do
      # which_children/1 lists the children in the reverse start order.
      ids =
        MqttLens.Supervisor
        |> Supervisor.which_children()
        |> Enum.map(&elem(&1, 0))
        |> Enum.reverse()

      pos = fn id ->
        Enum.find_index(ids, &(&1 == id)) ||
          flunk("#{inspect(id)} is not a child: #{inspect(ids)}")
      end

      sessions = pos.(MqttLens.Auth.Sessions)
      flows = pos.(MqttLens.Auth.Flows)
      pubsub = pos.(Phoenix.PubSub.Supervisor)
      endpoint = pos.(MqttLensWeb.Endpoint)

      assert pubsub < sessions
      assert sessions < flows
      assert flows < endpoint
    end
  end

  # --- ml-afc.5.1: crash reports and unknown messages (T17) ------------------

  describe "crash reports and unknown messages (T17, ml-afc.5.1)" do
    setup do
      # A leak at any level counts, so the test lets each level through.
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)
      :ok
    end

    test "a crash in a create/1 call logs no token, token hash, id_token or socket ID",
         %{clock: clock} do
      {pid, fail} = start_failing_sessions(clock)

      arm(fail)
      {result, log, requests} = crash_call(pid, fn -> Sessions.create(attrs("alice")) end)

      assert {:exit, _} = result, "the injected clock failure did not crash the call"
      assert log =~ "terminating", "no crash report was captured: #{inspect(log)}"

      secrets = long_binaries(requests)
      assert secrets != [], "the create request held no secret: #{inspect(requests)}"

      refute_leak(log, @id_token)
      Enum.each(secrets, &refute_leak(log, &1))
    end

    test "a crash in a lookup/1 or touch/1 call logs no token, hash or socket ID",
         %{clock: clock} do
      for op <- [&Sessions.lookup/1, &Sessions.touch/1] do
        {pid, fail} = start_failing_sessions(clock)
        token = create!("alice")

        arm(fail)
        {result, log, requests} = crash_call(pid, fn -> op.(token) end)

        assert {:exit, reason} = result, "the injected clock failure did not crash the call"
        assert log =~ "terminating", "no crash report was captured: #{inspect(log)}"

        for secret <- [token | long_binaries(requests)], do: refute_leak(log, secret)
        refute_leak(log, @id_token)

        # Fix (1) of ml-afc.5.1: the client sends no raw token to the process,
        # so the exit reason of the caller (which holds the request) has none.
        text = inspect(reason, limit: :infinity, printable_limit: :infinity)

        for form <- token_forms(token) do
          refute String.contains?(text, form), "the call request holds the raw token"
          refute String.contains?(text, inspect(form)), "the call request holds the raw token"
        end

        stop_supervised!(Sessions)
      end
    end

    test ":sys.get_status/1 shows no token, token hash, id_token or socket ID",
         %{clock: clock} do
      pid = start_sessions(clock)
      tokens = for sub <- ["alice", "bob", "carol"], do: create!(sub)
      Enum.each(tokens, fn t -> assert {:ok, _} = Sessions.lookup(t) end)

      text = inspect(:sys.get_status(pid), limit: :infinity, printable_limit: :infinity)

      refute_leak(text, @id_token)
      Enum.each(tokens, &refute_leak(text, &1))
    end

    test "an unknown call, cast or info message does not stop Sessions and leaks nothing",
         %{clock: clock} do
      pid = start_sessions(clock)
      token = create!("alice")
      msg = {:unknown_request, token, @id_token, socket_id(token)}

      {reply, call_log} =
        with_log(fn -> exit_or_value(fn -> GenServer.call(Sessions, msg, 2_000) end) end)

      assert {:returned, value} = reply, "an unknown call gave no reply: #{inspect(reply)}"
      assert_alive(pid)

      {_, cast_log} =
        with_log(fn ->
          GenServer.cast(Sessions, msg)
          exit_or_value(fn -> :sys.get_state(pid) end)
        end)

      assert_alive(pid)

      {_, info_log} =
        with_log(fn ->
          send(pid, msg)
          exit_or_value(fn -> :sys.get_state(pid) end)
        end)

      assert_alive(pid)
      assert {:ok, _} = Sessions.lookup(token)

      reply_text = inspect(value, limit: :infinity, printable_limit: :infinity)

      for text <- [reply_text, call_log, cast_log, info_log] do
        refute_leak(text, token)
        refute_leak(text, @id_token)
      end
    end
  end

  # A Sessions process whose clock raises one time after arm/1.
  defp start_failing_sessions(clock, opts \\ []) do
    fail = :atomics.new(1, signed: true)

    clock_fn = fn ->
      if :atomics.compare_exchange(fail, 1, 1, 0) == :ok, do: raise("injected clock failure")
      :atomics.get(clock, 1)
    end

    {start_sessions(clock, Keyword.put(opts, :clock, clock_fn)), fail}
  end

  defp arm(fail), do: :atomics.put(fail, 1, 1)

  defp assert_alive(pid) do
    assert Process.alive?(pid), "the Sessions process stopped"
    assert Process.whereis(Sessions) == pid, "the Sessions process was restarted"
  end

  defp exit_or_value(fun) do
    {:returned, fun.()}
  catch
    :exit, reason -> {:exit, reason}
  end

  # Runs `fun` with a trace of the messages that `pid` receives. Returns the
  # result, the captured log and the requests of the calls to `pid`.
  defp crash_call(pid, fun) do
    :erlang.trace(pid, true, [:receive])
    {result, log} = with_log(fn -> exit_or_value(fun) end)

    try do
      :erlang.trace(pid, false, [:receive])
    rescue
      ArgumentError -> :ok
    end

    ref = :erlang.trace_delivered(pid)

    receive do
      {:trace_delivered, ^pid, ^ref} -> :ok
    after
      2_000 -> flunk("the trace messages were not delivered")
    end

    {result, log, traced_requests(pid, [])}
  end

  defp traced_requests(pid, acc) do
    receive do
      {:trace, ^pid, :receive, {:"$gen_call", _from, request}} ->
        traced_requests(pid, [request | acc])

      {:trace, ^pid, _, _} ->
        traced_requests(pid, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  # All binaries of 32 bytes or more in a term (tokens, hashes, id_tokens).
  defp long_binaries(term), do: term |> binaries() |> Enum.filter(&(byte_size(&1) >= 32))

  defp binaries(b) when is_binary(b), do: [b]
  defp binaries(t) when is_tuple(t), do: t |> Tuple.to_list() |> binaries()
  defp binaries(l) when is_list(l), do: Enum.flat_map(l, &binaries/1)
  defp binaries(%_{} = s), do: s |> Map.from_struct() |> binaries()
  defp binaries(m) when is_map(m), do: m |> Map.to_list() |> binaries()
  defp binaries(_), do: []

  # The raw, hex and Base64 forms of a secret, of its decoded bytes, of its
  # SHA-256 hash, and the socket ID of that hash.
  defp leak_forms(secret) do
    hash = :crypto.hash(:sha256, secret)

    decoded =
      case Base.url_decode64(secret, padding: false) do
        {:ok, bytes} -> encodings(bytes)
        :error -> []
      end

    encodings(secret) ++
      decoded ++ encodings(hash) ++ ["sessions:" <> Base.encode16(hash, case: :lower)]
  end

  defp encodings(b) do
    [
      b,
      Base.encode16(b, case: :lower),
      Base.encode16(b, case: :upper),
      Base.encode64(b),
      Base.url_encode64(b),
      Base.url_encode64(b, padding: false)
    ]
  end

  defp refute_leak(text, secret) do
    for form <- leak_forms(secret) do
      refute String.contains?(text, form), "a secret (raw, hex or Base64) is in: #{text}"
      refute String.contains?(text, inspect(form)), "a secret (inspect form) is in: #{text}"
    end
  end

  # --- ml-afc.5.2: the default clock ----------------------------------------

  describe "default clock (ml-afc.5.2)" do
    test "with no :clock option, create, lookup, touch and delete work" do
      start_supervised!({Sessions, []})
      token = create!("alice")

      assert {:ok, session} = Sessions.lookup(token)
      assert is_integer(session.created_at)
      assert session.last_active_at == session.created_at

      assert :ok = Sessions.touch(token)
      assert {:ok, touched} = Sessions.lookup(token)
      assert touched.created_at == session.created_at
      assert touched.last_active_at >= session.last_active_at

      assert :ok = Sessions.delete(token)
      assert {:error, _} = Sessions.lookup(token)
    end
  end

  # --- ml-afc.5.3: delete/1 of a bad token ----------------------------------

  describe "delete/1 of a bad token (ml-afc.5.3)" do
    test "delete/1 of nil or a non-binary does not raise and fails closed as lookup/touch",
         %{clock: clock} do
      pid = start_sessions(clock)
      token = create!("alice")
      id = subscribe(token)

      for bad <- [nil, 42, %{}, :token, [~c"x"], {:token}] do
        expected = Sessions.lookup(bad)
        assert {:error, _} = expected
        assert Sessions.touch(bad) == expected
        assert Sessions.delete(bad) == expected, "delete(#{inspect(bad)})"
      end

      assert_alive(pid)
      assert {:ok, _} = Sessions.lookup(token)
      refute_received %Broadcast{topic: ^id}
    end
  end
end
