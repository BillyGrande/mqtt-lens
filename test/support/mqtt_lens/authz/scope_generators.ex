defmodule MqttLens.Authz.ScopeGenerators do
  @moduledoc """
  StreamData generators for roles, user groups and view filters (ml-1qx.2).

  A role is a plain map with string keys, as it comes from the config file:
  `"name"`, `"groups"`, `"allow"` and `"deny"`. The tests give these maps to
  `MqttLens.Authz.Role.new/1`. This module does not call `MqttLens.Authz`.

  The group alphabet is small, so that roles often apply to the user. The
  filters come from `MqttLens.Authz.TopicGenerators` and from a short list of
  usual filters (`#`, `$SYS/#`, `+/#`), so that many topics are visible.
  """

  alias MqttLens.Authz.TopicGenerators, as: Gen
  alias MqttLens.Authz.TopicReference
  alias StreamData, as: SD

  @groups ["/mqtt-lens/dev", "/mqtt-lens/ops", "/mqtt-lens/dev/sub", "/MQTT-LENS/dev"]

  @common_filters ["#", "$SYS/#", "+/#", "a/#", "+", "$SYS/+", "a"]

  @doc "The fixed list of group names that the generators use."
  def group_names, do: @groups

  @doc "One group name from the small alphabet."
  def group, do: SD.member_of(@groups)

  @doc "A list of user groups (0 to 3). It is seldom empty."
  def user_groups do
    SD.frequency([
      {9, SD.list_of(group(), min_length: 1, max_length: 3)},
      {1, SD.constant([])}
    ])
  end

  @doc "A valid topic filter. Often a usual filter, else a random one."
  def filter do
    SD.frequency([{2, Gen.filter()}, {3, SD.member_of(@common_filters)}])
  end

  @doc "A valid topic name."
  def topic, do: Gen.topic()

  @doc "A role map with the name `name`. All values are valid."
  def role_map(name) do
    {SD.list_of(group(), min_length: 1, max_length: 2), SD.list_of(filter(), max_length: 3),
     SD.list_of(filter(), max_length: 2)}
    |> SD.tuple()
    |> SD.map(fn {groups, allow, deny} ->
      %{"name" => name, "groups" => groups, "allow" => allow, "deny" => deny}
    end)
  end

  @doc "A list of 0 to 4 role maps with the unique names role-0, role-1, ... It is seldom empty."
  def role_maps do
    count = SD.frequency([{1, SD.constant(0)}, {9, SD.integer(1..4)}])

    SD.bind(count, fn count ->
      0..(count - 1)//1
      |> Enum.map(&role_map("role-#{&1}"))
      |> SD.fixed_list()
    end)
  end

  @doc """
  A list of 1 to 3 role maps with many filters: up to 20 allow and 20 deny
  filters each (ml-1qx.2.1.2). The names are big-0, big-1, ...
  """
  def many_filters_role_maps do
    SD.bind(SD.integer(1..3), fn count ->
      0..(count - 1)//1
      |> Enum.map(&many_filters_role_map("big-#{&1}"))
      |> SD.fixed_list()
    end)
  end

  defp many_filters_role_map(name) do
    {SD.list_of(group(), min_length: 1, max_length: 2), SD.list_of(filter(), max_length: 20),
     SD.list_of(filter(), max_length: 20)}
    |> SD.tuple()
    |> SD.map(fn {groups, allow, deny} ->
      %{"name" => name, "groups" => groups, "allow" => allow, "deny" => deny}
    end)
  end

  @doc "A list of 0 to 3 view filters."
  def view_filters, do: SD.list_of(filter(), max_length: 3)

  @doc """
  A binary that is not a valid topic filter (ml-1qx.2.1). It has a misplaced
  `+` or `#`, is empty, has bytes that are not valid UTF-8, has U+0000, or is
  a random binary. A random binary that is a valid filter gets the suffix
  `/#/x`, so that its `#` is not the last level.
  """
  def invalid_filter do
    random =
      SD.map(Gen.any_binary(), fn value ->
        if TopicReference.valid_filter?(value), do: value <> "/#/x", else: value
      end)

    SD.one_of([
      Gen.misplaced_plus_filter(),
      Gen.misplaced_hash_filter(),
      SD.member_of(["", "secret/#/x", <<"a/", 0xFF>>, <<"a/", 0, "/b">>]),
      random
    ])
  end

  @doc """
  An element of a filter list that `MqttLens.Authz.Role.new/1` rejects: an
  invalid filter (often) or a term that is not a binary.
  """
  def bad_filter_element do
    SD.frequency([{4, invalid_filter()}, {1, Gen.non_binary_term()}])
  end
end
