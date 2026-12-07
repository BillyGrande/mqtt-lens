defmodule MqttLens.Authz do
  @moduledoc """
  Pure, deny-by-default decisions about what a user may see.

  `compile/2` builds a `MqttLens.Authz.Scope` from roles and user groups.
  `visible?/2` decides for one topic. `narrow/2` adds a view filter that can
  only hide more topics.
  """

  alias MqttLens.Authz.Role
  alias MqttLens.Authz.Scope
  alias MqttLens.Authz.Topic

  @doc """
  Builds a scope from the roles that apply to the user groups. A role applies
  when one of its groups equals one of the user groups. With no role, the scope
  sees nothing.
  """
  @spec compile([Role.t()], [String.t()]) :: Scope.t()
  def compile(roles, user_groups) do
    applied = checked_applied(roles, user_groups)

    %Scope{
      roles: Enum.map(applied, & &1.name),
      allow: Enum.flat_map(applied, & &1.allow),
      deny: Enum.flat_map(applied, & &1.deny)
    }
  end

  @doc "Returns the names of the roles that apply to the user groups."
  @spec roles_for_groups([Role.t()], [String.t()]) :: [String.t()]
  def roles_for_groups(roles, user_groups) do
    roles |> checked_applied(user_groups) |> Enum.map(& &1.name)
  end

  @doc """
  Returns `true` only for a valid topic when some allow filter matches, no deny
  filter matches and every view filter matches. Any other input gives `false`.
  """
  @spec visible?(Scope.t(), term()) :: boolean()
  def visible?(%Scope{allow: allow, deny: deny, view: view}, topic) do
    Topic.validate_topic(topic) == :ok and valid_scope?(allow, deny, view) and
      Enum.any?(allow, &Topic.matches?(&1, topic)) and
      not Enum.any?(deny, &Topic.matches?(&1, topic)) and
      Enum.all?(view, &Topic.matches?(&1, topic))
  end

  @doc """
  Adds a validated filter to the view of the scope. The result never shows a
  topic that the scope did not show before.
  """
  @spec narrow(Scope.t(), term()) :: {:ok, Scope.t()} | {:error, Topic.reason()}
  def narrow(%Scope{view: view} = scope, filter) do
    with :ok <- Topic.validate_filter(filter) do
      {:ok, %Scope{scope | view: view ++ [filter]}}
    end
  end

  # One source of truth: if any role is invalid, no role applies (fail closed).
  defp checked_applied(roles, user_groups) do
    if valid_roles?(roles), do: applied(roles, user_groups), else: []
  end

  defp valid_roles?(roles) do
    roles == [] or
      (match?([_ | _], roles) and match?({:ok, _}, Role.check(hd(roles))) and
         valid_roles?(tl(roles)))
  end

  defp valid_scope?(allow, deny, view) do
    Role.valid_filters?(allow) and Role.valid_filters?(deny) and Role.valid_filters?(view)
  end

  defp applied(roles, user_groups) do
    Enum.filter(roles, fn %Role{groups: groups} ->
      Enum.any?(groups, &(&1 in user_groups))
    end)
  end
end
