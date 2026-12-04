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

  @doc "A list of 0 to 3 view filters."
  def view_filters, do: SD.list_of(filter(), max_length: 3)
end
