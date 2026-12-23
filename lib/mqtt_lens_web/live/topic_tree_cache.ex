defmodule MqttLensWeb.TopicTreeCache do
  @moduledoc """
  Builds the topic tree of `MqttLensWeb.TopicsLive` and keeps the results, so that pages
  with the same view share one build.

  A view is the access of a page and its open nodes. The access is `Scope.checked`, the
  only part of a scope that `MqttLens.Authz.visible?/2` uses. The key of a result is that
  full term and the open nodes, so a result never goes to a page with a different access.

  A kept result is used when no topic was added since its build, or when its build started
  after the oldest time that the caller accepts. A result of an earlier Store is never
  used. The builds run one at a time in this process.
  """

  use GenServer

  alias MqttLens.Authz.Scope
  alias MqttLens.Store
  alias MqttLensWeb.TopicTree

  @type tree :: %{nodes: [map()], more: non_neg_integer()}

  @max_children 500
  # The limits of the kept results. The newest result is always kept, also when it is
  # larger, so that the calls that wait for it share its build.
  @max_bytes 32 * 1024 * 1024
  @max_results 256

  @doc "Starts the cache with the name of the module."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  The tree of the topics that `scope` shows, with the children of the `expanded` nodes. It
  has at least all topics that were in the Store `max_age_ms` before the call.

  The call has no timeout: a process waits for one call at a time, so the queue is never
  longer than the number of pages and requests, and each build ends.
  """
  @spec fetch(Scope.t(), MapSet.t(binary()), non_neg_integer()) :: tree()
  def fetch(%Scope{} = scope, %MapSet{} = expanded, max_age_ms \\ 0) do
    # The time of the call, not the time when the cache reads it.
    since = System.monotonic_time() - System.convert_time_unit(max_age_ms, :millisecond, :native)
    GenServer.call(__MODULE__, {:fetch, scope, expanded, since}, :infinity)
  end

  # --- GenServer --------------------------------------------------------------

  @impl true
  def init(:ok) do
    Process.flag(:message_queue_data, :off_heap)
    {:ok, %{results: %{}, bytes: 0}}
  end

  @impl true
  def handle_call({:fetch, %Scope{} = scope, expanded, since}, _from, state) do
    key = {scope.checked, expanded}
    # Read before the topic list, so that the list has at least the topics of the version.
    version = Store.topics_version()

    case state.results do
      _any when version == nil ->
        {:reply, %{nodes: [], more: 0}, state}

      %{^key => result} ->
        if usable?(result, version, since),
          do: {:reply, result.tree, state},
          else: build_reply(state, key, version, scope, expanded)

      _none ->
        build_reply(state, key, version, scope, expanded)
    end
  end

  # An unknown call stops the cache with an atom reason, with no argument in a crash
  # report (T17).
  def handle_call(_msg, _from, state), do: {:stop, :unexpected_call, state}

  @impl true
  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # No topic name and no filter in a status or a crash report (T17).
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, %{results: map_size(status.state.results), bytes: status.state.bytes})
    |> Map.replace(:message, :redacted)
    |> Map.replace(:reason, :redacted)
    |> Map.replace(:log, [])
  end

  # --- results ----------------------------------------------------------------

  # The version has the id of the Store start and the number of topics.
  defp usable?(%{version: version}, version, _since), do: true

  defp usable?(%{version: {start, _}, built_at: built_at}, {start, _}, since),
    do: built_at > since

  defp usable?(_result, _version, _since), do: false

  defp build_reply(state, key, version, scope, expanded) do
    built_at = System.monotonic_time()
    tree = branch(Store.topics(), scope, expanded, nil)
    # The list of all names is garbage now. It must not stay until the next build.
    :erlang.garbage_collect()

    bytes = :erlang.external_size({key, tree})
    result = %{tree: tree, version: version, built_at: built_at, bytes: bytes}
    {:reply, tree, state |> drop(key) |> put(key, result) |> evict(key)}
  end

  defp put(state, key, result) do
    %{results: Map.put(state.results, key, result), bytes: state.bytes + result.bytes}
  end

  defp drop(state, key) do
    case Map.pop(state.results, key) do
      {nil, _results} -> state
      {old, results} -> %{results: results, bytes: state.bytes - old.bytes}
    end
  end

  # Drops the oldest results, but never the newest one.
  defp evict(%{results: results, bytes: bytes} = state, newest)
       when map_size(results) > 1 and (bytes > @max_bytes or map_size(results) > @max_results) do
    {oldest, _result} =
      results
      |> Map.delete(newest)
      |> Enum.min_by(fn {_key, result} -> result.built_at end)

    state |> drop(oldest) |> evict(newest)
  end

  defp evict(state, _newest), do: state

  # --- build ------------------------------------------------------------------

  defp branch(topics, scope, expanded, prefix) do
    {shown, rest} = topics |> TopicTree.children(scope, prefix) |> Enum.split(@max_children)

    nodes =
      Enum.map(shown, fn child ->
        expandable? = child.count > 1 or not child.topic?

        below =
          if expandable? and MapSet.member?(expanded, child.node),
            do: branch(topics, scope, expanded, child.node)

        Map.merge(child, %{expandable?: expandable?, branch: below})
      end)

    %{nodes: nodes, more: length(rest)}
  end
end
