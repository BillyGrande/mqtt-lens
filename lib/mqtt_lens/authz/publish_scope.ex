defmodule MqttLens.Authz.PublishScope do
  @moduledoc """
  The permission to send. It is separate from the read `MqttLens.Authz.Scope`,
  and no function takes one in place of the other.

  A topic is permitted when a `publish` filter of an applied role matches it and
  no `deny` filter of an applied role matches it. `allow` has no effect.

  `checked` is a closure that `compile/2` makes. It holds the filters in a
  checked, pre-split form. `permits?/2` and `permits_any?/1` use only this closure,
  and only when it is a closure of this module. Thus a hand-made value permits nothing.
  `inspect/1` shows only the role names.
  """

  alias MqttLens.Authz.Role
  alias MqttLens.Authz.Topic

  @derive {Inspect, only: [:roles]}
  defstruct roles: [], checked: nil

  @type t :: %__MODULE__{roles: [String.t()], checked: (term() -> boolean()) | nil}

  @doc """
  Builds the permission from the roles that apply to the user groups, with
  `MqttLens.Authz.Role.applied/2`. The deny filters come from all applied roles,
  also from roles with no publish filter.
  """
  @spec compile([Role.t()], [String.t()]) :: t()
  def compile(roles, user_groups) do
    applied = Role.applied(roles, user_groups)
    publish = Enum.flat_map(applied, & &1.publish)
    deny = Enum.flat_map(applied, & &1.deny)

    %__MODULE__{
      roles: Enum.map(applied, & &1.name),
      checked: seal(Enum.map(publish, &Topic.split/1), Enum.map(deny, &Topic.split/1))
    }
  end

  @doc """
  Returns `true` only for a valid topic name that the permission includes. Any
  other input gives `false`.
  """
  @spec permits?(t(), term()) :: boolean()
  def permits?(%__MODULE__{checked: checked}, topic) do
    if sealed?(checked) and Topic.validate_topic(topic) == :ok do
      checked.(Topic.split(topic))
    else
      false
    end
  end

  def permits?(_other, _topic), do: false

  @doc """
  Returns `true` only when `permits?/2` is `true` for one topic name or more. It gives no
  filter back. The page uses it to decide if it shows the send form (P4.14). It is no
  control: each send is checked with `permits?/2`.
  """
  @spec permits_any?(term()) :: boolean()
  def permits_any?(%__MODULE__{checked: checked}), do: sealed?(checked) and checked.(:any)
  def permits_any?(_other), do: false

  defp seal(publish, deny) do
    fn
      :any -> Enum.any?(publish, &(not matched?(deny, sample(&1, deny))))
      topic_levels -> matched?(publish, topic_levels) and not matched?(deny, topic_levels)
    end
  end

  defp matched?(filters, topic_levels),
    do: Enum.any?(filters, &Topic.matches_levels?(&1, topic_levels))

  # One topic of the publish filter. Each "+" becomes a level that no deny filter names.
  # Thus a deny filter that matches this topic also matches each other topic of the filter.
  defp sample(levels, deny) do
    named = deny |> Enum.concat() |> MapSet.new()
    other = "" |> Stream.iterate(&(&1 <> "a")) |> Enum.find(&(not MapSet.member?(named, &1)))
    Enum.map(levels, fn level -> if level == "+", do: other, else: level end)
  end

  defp sealed?(fun) when is_function(fun, 1) do
    Function.info(fun, :module) == {:module, __MODULE__} and
      Function.info(fun, :type) == {:type, :local}
  end

  defp sealed?(_other), do: false
end
