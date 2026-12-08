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

    allow = Enum.flat_map(applied, & &1.allow)
    deny = Enum.flat_map(applied, & &1.deny)

    %Scope{
      roles: Enum.map(applied, & &1.name),
      allow: allow,
      deny: deny,
      checked: seal(Enum.map(allow, &Topic.split/1), Enum.map(deny, &Topic.split/1), [])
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
  def visible?(%Scope{checked: checked}, topic) do
    if sealed?(checked) and Topic.validate_topic(topic) == :ok do
      checked.({:visible, Topic.split(topic)})
    else
      false
    end
  end

  def visible?(_other, _topic), do: false

  @doc """
  Adds a validated filter to the view of the scope. The result never shows a
  topic that the scope did not show before.
  """
  @spec narrow(Scope.t(), term()) ::
          {:ok, Scope.t()} | {:error, Topic.reason() | :not_a_scope | :bad_view}
  def narrow(%Scope{view: view, checked: checked} = scope, filter) do
    with :ok <- Topic.validate_filter(filter),
         :ok <- check_view(view) do
      view = if is_list(view), do: view ++ [filter], else: [filter]

      if sealed?(checked) do
        {allow, deny, views} = checked.(:parts)

        {:ok,
         %Scope{scope | view: view, checked: seal(allow, deny, views ++ [Topic.split(filter)])}}
      else
        {:ok, %Scope{scope | view: view}}
      end
    end
  end

  def narrow(_other, _filter), do: {:error, :not_a_scope}

  defp check_view(view) when is_list(view),
    do: if(proper_list?(view), do: :ok, else: {:error, :bad_view})

  defp check_view(_other), do: :ok

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_other), do: false

  defp binaries?([]), do: true
  defp binaries?([item | rest]) when is_binary(item), do: binaries?(rest)
  defp binaries?(_other), do: false

  # The stored form is a closure. Its levels are in its environment, so code
  # cannot change one part of it. visible?/2 and narrow/2 trust only a closure
  # that is local to this module (the check is a few calls of fun_info).
  defp seal(allow, deny, view) do
    fn
      :parts ->
        {allow, deny, view}

      {:visible, topic_levels} ->
        Enum.any?(allow, &Topic.matches_levels?(&1, topic_levels)) and
          not Enum.any?(deny, &Topic.matches_levels?(&1, topic_levels)) and
          Enum.all?(view, &Topic.matches_levels?(&1, topic_levels))
    end
  end

  defp sealed?(fun) when is_function(fun, 1) do
    Function.info(fun, :module) == {:module, __MODULE__} and
      Function.info(fun, :type) == {:type, :local}
  end

  defp sealed?(_other), do: false

  # One source of truth: if any role is invalid, no role applies (fail closed).
  defp checked_applied(roles, user_groups) do
    if binaries?(user_groups) and valid_roles?(roles),
      do: applied(roles, user_groups),
      else: []
  end

  defp valid_roles?(roles) do
    roles == [] or
      (match?([_ | _], roles) and match?({:ok, _}, Role.check(hd(roles))) and
         valid_roles?(tl(roles)))
  end

  defp applied(roles, user_groups) do
    Enum.filter(roles, fn %Role{groups: groups} ->
      Enum.any?(groups, &(&1 in user_groups))
    end)
  end
end
