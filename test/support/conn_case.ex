defmodule MqttLensWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use MqttLensWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint MqttLensWeb.Endpoint

      use MqttLensWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      # build_conn/0 comes from MqttLensWeb.ConnCase (one peer address per conn).
      import Phoenix.ConnTest, except: [build_conn: 0]
      import MqttLensWeb.ConnCase
    end
  end

  setup _tags do
    {:ok, conn: build_conn()}
  end

  # --- peer address (ml-afc.11) ----------------------------------------------

  @doc """
  As `Phoenix.ConnTest.build_conn/0`, but each conn is a new client: it has its
  own TCP peer address in 100.64.0.0/10. A recycled conn keeps its address.

  Reason: `/auth/*` has a rate limit per client IP, with no exception for
  tests. With one address for all tests, the tests would block each other.
  """
  def build_conn, do: put_peer(Phoenix.ConnTest.build_conn(), next_peer())

  @doc "Sets the TCP peer address of a test conn, as Bandit does for a real one."
  def put_peer(conn, ip) when is_tuple(ip) do
    %{conn | remote_ip: ip}
    |> Plug.Test.put_peer_data(%{address: ip, port: 111_317, ssl_cert: nil})
  end

  # 100.64.0.0/10 has 2^22 addresses. A monotonic integer goes up by 1, so an
  # address comes back only after 2^22 conns.
  defp next_peer do
    n = rem(System.unique_integer([:positive, :monotonic]), 4_194_304)
    <<b::6, c::8, d::8>> = <<n::22>>
    {100, 64 + b, c, d}
  end

  # --- session helpers (ml-afc.6) --------------------------------------------

  alias MqttLens.Auth.Sessions

  @t0 1_000_000_000

  @doc "The start time of the injected session clock."
  def t0, do: @t0

  @doc """
  Replaces the application child `MqttLens.Auth.Sessions` with a process that
  uses an injected clock (an atomics counter, in milliseconds). The
  application child comes back at the end of the test. Use only in tests
  that are not async (the process has a registered name).
  """
  def start_test_sessions(opts \\ []) do
    case Supervisor.terminate_child(MqttLens.Supervisor, Sessions) do
      :ok ->
        ExUnit.Callbacks.on_exit(fn ->
          Supervisor.restart_child(MqttLens.Supervisor, Sessions)
        end)

      {:error, :not_found} ->
        :ok
    end

    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @t0)
    opts = Keyword.put_new(opts, :clock, fn -> :atomics.get(clock, 1) end)
    ExUnit.Callbacks.start_supervised!({Sessions, opts})
    clock
  end

  @doc "Sets the injected session clock to `t` milliseconds."
  def set_time(clock, t), do: :atomics.put(clock, 1, t)

  @doc "Session attributes as the login callback gives them to Sessions.create/1."
  def session_attrs(extra \\ %{}) do
    Map.merge(
      %{
        sub: "user-1",
        email: "alice@example.org",
        name: "Alice",
        roles: ["viewer"],
        scope: %MqttLens.Authz.Scope{roles: ["viewer"]},
        id_token: "eyJ.test-id-token-do-not-show.sig"
      },
      extra
    )
  end

  @doc "Creates a session in MqttLens.Auth.Sessions. Returns the token."
  def create_session!(extra \\ %{}) do
    {:ok, token} = Sessions.create(session_attrs(extra))
    token
  end

  @doc """
  The Phoenix session map that `MqttLensWeb.Auth.log_in/2` makes for `token`.
  The tests do not depend on the name of the session key.
  """
  def session_for(token) do
    build_conn()
    |> Plug.Test.init_test_session(%{})
    |> MqttLensWeb.Auth.log_in(token)
    |> Plug.Conn.get_session()
  end

  @doc "The name of the session key that holds the token."
  def token_key(token) do
    [key] = for {key, ^token} <- session_for(token), do: key
    key
  end

  @doc "A test conn with the Phoenix session of `token` (as after login)."
  def logged_in_conn(token) do
    Plug.Test.init_test_session(build_conn(), session_for(token))
  end

  @doc ~s{The live_socket_id of a session token: "sessions:" and hex of SHA-256(token).}
  def socket_id(token),
    do: "sessions:" <> Base.encode16(:crypto.hash(:sha256, token), case: :lower)

  @doc """
  Deletes all sessions in the ETS tables of MqttLens.Auth.Sessions with no
  broadcast. The session is then gone, but no "disconnect" message comes.
  """
  def wipe_sessions_silently do
    :sys.replace_state(Sessions, fn state ->
      values =
        if is_struct(state), do: Map.values(Map.from_struct(state)), else: Map.values(state)

      for value <- values, ets_table?(value), do: :ets.delete_all_objects(value)

      state
    end)

    :ok
  end

  defp ets_table?(value) when is_reference(value) or (is_atom(value) and not is_nil(value)),
    do: :ets.info(value) != :undefined

  defp ets_table?(_), do: false
end
