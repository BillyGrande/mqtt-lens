defmodule MqttLens.TestApp do
  @moduledoc """
  Test support for the application tree (ml-mna.6).

  In the `:test` env the application starts the ingest supervisor with `Store` and
  `Dispatcher` (no `Broker`). The unit tests of `Store`, `Dispatcher` and `Broker` start their
  own processes with the registered names `MqttLens.Store` and `MqttLens.Dispatcher`. Thus this
  file stops the ingest supervisor of the application after the start (the child spec stays in
  `MqttLens.Supervisor`). Tests that need it call `start_ingest/0` or `restart_app/1`, and
  restore the state with `stop_ingest/0` or `restore_app/1`.

  The ingest supervisor has no module and no fixed id (architecture/supervision-tree.md,
  "Start order"). It is the child of `MqttLens.Supervisor` of type `:supervisor` whose children
  include `MqttLens.Store`.
  """

  @app :mqtt_lens
  @env_keys [:start_broker, :broker, :limits]

  @doc "The `{id, pid}` of the ingest supervisor child, or `nil`."
  def ingest_child do
    MqttLens.Supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {id, pid, :supervisor, _} when is_pid(pid) ->
        ids = pid |> Supervisor.which_children() |> Enum.map(&elem(&1, 0))
        if MqttLens.Store in ids, do: {id, pid}

      _ ->
        nil
    end)
  end

  @doc """
  The id of the ingest supervisor child, also when it is stopped, or `nil`. The id of a
  running child is kept in `:persistent_term`, so `start_ingest/0` finds it after a stop.
  """
  def ingest_child_id do
    case ingest_child() do
      {id, _pid} ->
        :persistent_term.put({__MODULE__, :ingest_id}, id)
        id

      nil ->
        :persistent_term.get({__MODULE__, :ingest_id}, nil)
    end
  end

  @doc "Stop the ingest supervisor of the application (no-op when it is not there)."
  def stop_ingest do
    case ingest_child_id() do
      nil -> :ok
      id -> Supervisor.terminate_child(MqttLens.Supervisor, id)
    end

    :ok
  end

  @doc "Start the ingest supervisor of the application again. Returns its pid or `nil`."
  def start_ingest do
    case ingest_child_id() do
      nil ->
        nil

      id ->
        case Supervisor.restart_child(MqttLens.Supervisor, id) do
          {:ok, pid} -> pid
          {:error, :running} -> elem(ingest_child(), 1)
          {:error, {:already_started, pid}} -> pid
        end
    end
  end

  @doc """
  Stop the application, put the env values (for example `:start_broker`, `:broker`, `:limits`,
  `:oidc`) and start it again. Returns the old env for `restore_app/1`.
  """
  def restart_app(env) when is_list(env) do
    keys = Enum.uniq(@env_keys ++ Keyword.keys(env))
    old = for key <- keys, do: {key, Application.fetch_env(@app, key)}
    :ok = Application.stop(@app)
    for {key, value} <- env, do: Application.put_env(@app, key, value)
    {:ok, _} = Application.ensure_all_started(@app)
    old
  end

  @doc "Stop the application, put back the old env, start it and stop the ingest supervisor."
  def restore_app(old) do
    _ = Application.stop(@app)

    for {key, value} <- old do
      case value do
        {:ok, v} -> Application.put_env(@app, key, v)
        :error -> Application.delete_env(@app, key)
      end
    end

    {:ok, _} = Application.ensure_all_started(@app)
    stop_ingest()
  end
end

MqttLens.TestApp.stop_ingest()

ExUnit.start(exclude: [:docker, :emqx, :integration])
