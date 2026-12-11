defmodule MqttLens.Auth.FlowsTest do
  @moduledoc """
  Tests of `MqttLens.Auth.Flows` (ml-afc.5, criteria 6, 7, 8).

  The stricter tests of round 2 come from the architect answers 2 and 4 and
  the owner decision of 2026-12-11 (comments on ml-afc.5).

  Specs: features/oidc-login.md ("Login flow", step 1 and step 2),
  features/sessions.md ("Sessions", the sweeper),
  architecture/supervision-tree.md ("Supervision tree").

  Contract under test:

    * `Flows.start_link/1` takes these options. A missing option has the
      spec value:
        * `:clock`: a 0-arity function that returns the time in milliseconds
          (an integer). The tests inject a clock, so they do not sleep.
        * `:ttl_ms` (default 5 min), `:max_flows` (default 10 000),
          `:sweep_interval_ms` (default 60 000).
      The GenServer state is a map or struct with the key
      `:sweep_interval_ms` (architect answer 4).
      The process has the registered name `MqttLens.Auth.Flows`. The tests
      stop the child of the application supervisor (if it exists), start
      their own process with `start_supervised/1`, and restart the
      application child at the end.
    * `put(attrs)` takes a map (the tests give `%{}`). `Flows` makes
      `state`, `nonce` and `pkce_verifier` itself with
      `:crypto.strong_rand_bytes/1` and stores them. It returns
      `{:ok, flow_id, flow}` or `{:error, :full}`. `flow` is a map or struct
      with the keys `:state`, `:nonce` and `:pkce_verifier`. Each of the
      three values is the URL-safe Base64 text (no padding) of 32 bytes:
      exactly 43 characters of `A-Z a-z 0-9 - _` (architect answer 2,
      RFC 7636 4.1). The flow ID is 256 bit: 32 bytes, or the URL-safe
      Base64 text (no padding) of 32 bytes.
    * `take(flow_id)` returns `{:ok, flow}` one time and deletes the flow.
      Else it returns `{:error, reason}`, also for a value that is not a
      binary (for example `nil` when the flow cookie is missing).
    * Tests read the ETS tables of the process inside the process
      (`:sys.replace_state/2`), so they work for `:protected` and
      `:private` tables.

  The tests are not async: the process has a registered name.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Auth.Flows

  @t0 1_000_000_000
  @min 60_000
  @ttl 5 * @min

  # --- helpers --------------------------------------------------------------

  setup do
    case Supervisor.terminate_child(MqttLens.Supervisor, Flows) do
      :ok ->
        on_exit(fn -> Supervisor.restart_child(MqttLens.Supervisor, Flows) end)

      {:error, :not_found} ->
        :ok
    end

    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @t0)
    %{clock: clock}
  end

  defp start_flows(clock, opts \\ []) do
    opts = Keyword.put_new(opts, :clock, fn -> :atomics.get(clock, 1) end)
    start_supervised!({Flows, opts})
  end

  defp set_time(clock, t), do: :atomics.put(clock, 1, t)

  defp put! do
    assert {:ok, id, flow} = Flows.put(%{})
    {id, flow}
  end

  defp decoded_size(value) when is_binary(value) and byte_size(value) == 32, do: 32

  defp decoded_size(value) when is_binary(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, bytes} -> byte_size(bytes)
      :error -> {:not_base64url, value}
    end
  end

  defp decoded_size(value), do: {:not_binary, value}

  # State, nonce and PKCE verifier: url-safe Base64, no padding, 32 bytes.
  defp assert_b64url_32(value) do
    assert is_binary(value), "not a binary: #{inspect(value)}"
    assert value =~ ~r/\A[A-Za-z0-9_-]{43}\z/, "not 43 url-safe Base64 characters"
    assert {:ok, bytes} = Base.url_decode64(value, padding: false)
    assert byte_size(bytes) == 32
  end

  defp secrets(flow), do: [flow.state, flow.nonce, flow.pkce_verifier]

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

  defp contains?(term, bytes) do
    :binary.match(:erlang.term_to_binary(term), bytes) != :nomatch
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

  # --- criterion 6: put/1 and take/1 ----------------------------------------

  describe "put/1 (criterion 6)" do
    test "the flow ID, state, nonce and PKCE verifier are 256 bit", %{clock: clock} do
      start_flows(clock)
      {id, flow} = put!()

      assert decoded_size(id) == 32
      assert decoded_size(flow.state) == 32
      assert decoded_size(flow.nonce) == 32
      assert decoded_size(flow.pkce_verifier) == 32
    end

    test "state, nonce and PKCE verifier are 43 url-safe Base64 characters (answer 2)",
         %{clock: clock} do
      start_flows(clock)

      for _ <- 1..20 do
        {_id, flow} = put!()
        Enum.each(secrets(flow), &assert_b64url_32/1)
      end
    end

    test "each value is new for each flow and in each flow", %{clock: clock} do
      start_flows(clock)
      flows = for _ <- 1..50, do: put!()

      values = Enum.flat_map(flows, fn {id, flow} -> [id | secrets(flow)] end)
      assert length(Enum.uniq(values)) == 50 * 4
    end
  end

  describe "take/1 (criterion 6)" do
    test "take/1 returns the flow one time, then an error", %{clock: clock} do
      start_flows(clock)
      {id, flow} = put!()

      assert {:ok, got} = Flows.take(id)
      assert got.state == flow.state
      assert got.nonce == flow.nonce
      assert got.pkce_verifier == flow.pkce_verifier

      assert {:error, _} = Flows.take(id)
    end

    test "take/1 of one flow does not touch other flows", %{clock: clock} do
      start_flows(clock)
      {a, _} = put!()
      {b, flow_b} = put!()

      assert {:ok, _} = Flows.take(a)
      assert {:ok, got} = Flows.take(b)
      assert got.state == flow_b.state
    end

    test "take/1 deletes the flow from the tables", %{clock: clock} do
      pid = start_flows(clock)
      {id, flow} = put!()
      assert contains?(dump_tables(pid), flow.nonce)

      assert {:ok, _} = Flows.take(id)

      rows = dump_tables(pid)
      Enum.each(secrets(flow), fn s -> refute contains?(rows, s) end)
    end

    test "an unknown, empty or non-binary flow ID is refused", %{clock: clock} do
      start_flows(clock)
      {_id, flow} = put!()
      unknown = :crypto.strong_rand_bytes(32)

      bad = [unknown, Base.url_encode64(unknown, padding: false), "", nil, 42, %{}]
      Enum.each(bad, fn b -> assert {:error, _} = Flows.take(b) end)

      # The state or nonce of a flow is not a flow ID.
      Enum.each(secrets(flow), fn s -> assert {:error, _} = Flows.take(s) end)
    end
  end

  describe "TTL (criterion 6)" do
    test "a flow just under 5 min old is valid", %{clock: clock} do
      start_flows(clock)
      {id, _} = put!()

      set_time(clock, @t0 + @ttl - 1)
      assert {:ok, _} = Flows.take(id)
    end

    test "a flow of 5 min is expired and deleted", %{clock: clock} do
      start_flows(clock)
      {id, _} = put!()

      set_time(clock, @t0 + @ttl)
      assert {:error, _} = Flows.take(id)

      # Deleted, not only refused: it is gone also at an earlier time.
      set_time(clock, @t0)
      assert {:error, _} = Flows.take(id)
    end

    test "a small TTL from the start options applies", %{clock: clock} do
      start_flows(clock, ttl_ms: 100)
      {a, _} = put!()
      {b, _} = put!()

      set_time(clock, @t0 + 99)
      assert {:ok, _} = Flows.take(a)

      set_time(clock, @t0 + 100)
      assert {:error, _} = Flows.take(b)
    end
  end

  describe "limit (criterion 6)" do
    test "the default limit is 10 000: then put/1 returns {:error, :full}", %{clock: clock} do
      start_flows(clock)
      ids = for _ <- 1..10_000, do: elem(put!(), 0)

      assert {:error, :full} = Flows.put(%{})
      assert {:ok, _} = Flows.take(hd(ids))
      assert {:ok, _} = Flows.take(List.last(ids))
    end

    test "when full, put/1 deletes no other flow", %{clock: clock} do
      start_flows(clock, max_flows: 3)
      flows = for _ <- 1..3, do: put!()

      assert {:error, :full} = Flows.put(%{})
      assert {:error, :full} = Flows.put(%{})

      Enum.each(flows, fn {id, flow} ->
        assert {:ok, got} = Flows.take(id)
        assert got.nonce == flow.nonce
      end)
    end

    test "after a take, put/1 works again", %{clock: clock} do
      start_flows(clock, max_flows: 2)
      {a, _} = put!()
      _ = put!()
      assert {:error, :full} = Flows.put(%{})

      assert {:ok, _} = Flows.take(a)
      assert {:ok, _, _} = Flows.put(%{})
    end
  end

  # --- criterion 7: sweeper -------------------------------------------------

  describe "sweeper (criterion 7)" do
    test "the sweeper deletes expired flows and keeps valid ones", %{clock: clock} do
      pid = start_flows(clock, sweep_interval_ms: 10)

      {old, old_flow} = put!()
      set_time(clock, @t0 + 4 * @min)
      {new, new_flow} = put!()

      set_time(clock, @t0 + @ttl)
      await_sweep(pid)

      rows = dump_tables(pid)
      Enum.each(secrets(old_flow), fn s -> refute contains?(rows, s) end)
      assert contains?(rows, new_flow.nonce)

      # Deleted, not only refused: it is gone also at an earlier time.
      set_time(clock, @t0 + 4 * @min)
      assert {:error, _} = Flows.take(old)
      assert {:ok, _} = Flows.take(new)
    end

    test "with no option, the sweep interval is 60 000 ms (answer 4)" do
      pid = start_supervised!({Flows, []})
      state = :sys.get_state(pid)

      assert is_map(state), "the state is not a map or struct: #{inspect(state)}"
      assert Map.fetch(state, :sweep_interval_ms) == {:ok, 60_000}
    end

    test "the sweeper runs again after each interval", %{clock: clock} do
      pid = start_flows(clock, sweep_interval_ms: 10)

      {_, first} = put!()
      set_time(clock, @t0 + @ttl)
      await_sweep(pid)
      refute contains?(dump_tables(pid), first.nonce)

      {_, second} = put!()
      set_time(clock, @t0 + 2 * @ttl)
      await_sweep(pid)
      refute contains?(dump_tables(pid), second.nonce)
    end
  end

  # --- criterion 8: table protection ----------------------------------------

  describe "ETS tables (criterion 8)" do
    test "the tables are :protected or :private and owned by the process",
         %{clock: clock} do
      pid = start_flows(clock)
      _ = put!()

      tabs = owned_tables(pid)
      assert tabs != [], "the Flows process owns no ETS table"

      for tab <- tabs do
        assert :ets.info(tab, :protection) in [:protected, :private]
        assert :ets.info(tab, :heir) == :none
      end
    end

    test "no other process can write the tables", %{clock: clock} do
      pid = start_flows(clock)
      {id, _} = put!()

      for tab <- owned_tables(pid) do
        assert_raise ArgumentError, fn -> :ets.insert(tab, {id, :forged}) end
        assert_raise ArgumentError, fn -> :ets.delete(tab, id) end
        assert_raise ArgumentError, fn -> :ets.delete_all_objects(tab) end
        assert_raise ArgumentError, fn -> :ets.delete(tab) end
      end

      assert {:ok, _} = Flows.take(id)
    end
  end
end
