defmodule MqttLensWeb.TopicTree do
  @moduledoc """
  The child levels of one node of the topic tree.

  The module is pure. Only topics that the scope shows count
  (features/authorization.md, "Where the check runs"), so a node is in the result only
  when the user can see at least one topic under it.
  """

  alias MqttLens.Authz
  alias MqttLens.Authz.Scope

  @type child :: %{
          level: binary(),
          node: binary(),
          count: pos_integer(),
          topic?: boolean()
        }

  @doc """
  The direct child levels of `prefix`, sorted by level. `nil` is the root.

  `topics` has no duplicates. `count` is the number of visible topics at or under the
  node. `topic?` is `true` when the node is itself a visible topic.
  """
  @spec children([binary()], Scope.t(), binary() | nil) :: [child()]
  def children(topics, %Scope{} = scope, prefix) do
    head = if prefix, do: prefix <> "/", else: ""
    head_size = byte_size(head)

    topics
    |> Enum.reduce(%{}, &add(&2, &1, head, head_size, scope))
    |> Enum.sort()
    |> Enum.map(fn {level, {count, topic?}} ->
      # A copy, so that a kept level does not keep the whole topic name in memory.
      level = :binary.copy(level)
      node = if prefix, do: head <> level, else: level
      %{level: level, node: node, count: count, topic?: topic?}
    end)
  end

  # Counts a visible topic below `head`. The prefix test is cheap, so it runs first.
  defp add(acc, topic, head, head_size, scope) do
    case topic do
      <<^head::binary-size(^head_size), rest::binary>> ->
        if Authz.visible?(scope, topic), do: count(acc, rest), else: acc

      _other ->
        acc
    end
  end

  # `rest` is the topic after the prefix. With one level only, the child is the topic.
  defp count(acc, rest) do
    [level | below] = :binary.split(rest, "/")
    {count, topic?} = Map.get(acc, level, {0, false})
    Map.put(acc, level, {count + 1, topic? or below == []})
  end
end
