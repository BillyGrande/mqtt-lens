defmodule MqttLens.Authz.Role do
  @moduledoc """
  A role: a name, the groups it applies to, and allow and deny topic filters.

  `new/1` checks every filter with `MqttLens.Authz.Topic.validate_filter/1`.
  `MqttLens.Authz.Topic.matches?/2` does not validate, so an invalid deny
  filter would match nothing and the deny would fail open.
  """

  alias MqttLens.Authz.Topic

  @keys ["allow", "deny", "groups", "name"]

  defstruct name: nil, groups: [], allow: [], deny: []

  @type t :: %__MODULE__{
          name: String.t(),
          groups: [String.t()],
          allow: [String.t()],
          deny: [String.t()]
        }

  @type reason ::
          :not_a_map
          | :bad_keys
          | :bad_name
          | :bad_groups
          | :bad_allow
          | :bad_deny
          | {:bad_filter, :allow | :deny, Topic.reason()}

  @doc """
  Builds a role from a map with the string keys `name`, `groups`, `allow` and
  `deny`. It never raises and never creates atoms from the input.
  """
  @spec new(term()) :: {:ok, t()} | {:error, reason()}
  def new(map) when is_map(map) do
    with :ok <- check_keys(map),
         {:ok, name} <- name(map["name"]),
         {:ok, groups} <- strings(map["groups"], :bad_groups),
         {:ok, allow} <- filters(map["allow"], :allow, :bad_allow),
         {:ok, deny} <- filters(map["deny"], :deny, :bad_deny) do
      {:ok, %__MODULE__{name: name, groups: groups, allow: allow, deny: deny}}
    end
  end

  def new(_other), do: {:error, :not_a_map}

  defp check_keys(map) do
    if map |> Map.keys() |> Enum.sort() == @keys, do: :ok, else: {:error, :bad_keys}
  end

  defp name(name) when is_binary(name), do: {:ok, name}
  defp name(_other), do: {:error, :bad_name}

  defp filters(list, kind, error) do
    with {:ok, list} <- strings(list, error),
         :ok <- validate_all(list, kind) do
      {:ok, list}
    end
  end

  defp validate_all([], _kind), do: :ok

  defp validate_all([filter | rest], kind) do
    case Topic.validate_filter(filter) do
      :ok -> validate_all(rest, kind)
      {:error, reason} -> {:error, {:bad_filter, kind, reason}}
    end
  end

  defp strings(list, error), do: strings(list, error, [])

  defp strings([], _error, acc), do: {:ok, Enum.reverse(acc)}

  defp strings([item | rest], error, acc) when is_binary(item),
    do: strings(rest, error, [item | acc])

  defp strings(_other, error, _acc), do: {:error, error}
end
