defmodule MqttLens.Authz.ScopeReference do
  @moduledoc """
  Simple reference for the visibility rule (test oracle for ml-1qx.2).

  It works on the plain role maps from `MqttLens.Authz.ScopeGenerators` and
  uses `MqttLens.Authz.TopicReference` for each match. It does not use
  `MqttLens.Authz`.

  Rule (features/authorization.md, Model and Where the check runs):

    * A role applies when one of its groups is equal to one of the user's
      groups (exact, case-sensitive string match).
    * A topic is visible only when it is a valid topic name, at least one allow
      filter of an applied role matches it, no deny filter of an applied role
      matches it, and every view filter matches it.
  """

  alias MqttLens.Authz.TopicReference

  @doc "The names of the roles that apply to the user groups, in role order."
  @spec applied_names([map()], [String.t()]) :: [String.t()]
  def applied_names(role_maps, user_groups) do
    role_maps |> applied(user_groups) |> Enum.map(& &1["name"])
  end

  @doc "True if the topic is visible for the user groups and the view filters."
  @spec visible?([map()], [String.t()], [String.t()], term()) :: boolean()
  def visible?(role_maps, user_groups, view, topic) do
    roles = applied(role_maps, user_groups)
    allow = Enum.flat_map(roles, & &1["allow"])
    deny = Enum.flat_map(roles, & &1["deny"])

    is_binary(topic) and TopicReference.valid_topic?(topic) and
      Enum.any?(allow, &TopicReference.matches?(&1, topic)) and
      not Enum.any?(deny, &TopicReference.matches?(&1, topic)) and
      Enum.all?(view, &TopicReference.matches?(&1, topic))
  end

  defp applied(role_maps, user_groups) do
    Enum.filter(role_maps, fn role -> Enum.any?(role["groups"], &(&1 in user_groups)) end)
  end
end
