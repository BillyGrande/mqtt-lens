defmodule MqttLens.Authz.Role do
  @moduledoc """
  A role: a name, the groups it applies to, and allow and deny topic filters.

  `new/1` checks every filter with `MqttLens.Authz.Topic.validate_filter/1`.
  `MqttLens.Authz.Topic.matches?/2` does not validate, so an invalid deny
  filter would match nothing and the deny would fail open.

  A name and each group must be valid UTF-8 of at most 256 bytes, not blank,
  and with no control, bidi or invisible character. `inspect/1` shows the name
  and the groups only, so that a log or an error text has no filter.
  """

  alias MqttLens.Authz.Topic

  @keys ["allow", "deny", "groups", "name"]
  # For the name and for each group.
  @max_text_bytes 256

  # The same set as the topic-mode escape set of MqttLens.Display: the control characters
  # and the code points with the Unicode property Default_Ignorable_Code_Point. The list is
  # written again here. test/mqtt_lens/authz/role_invisible_names_test.exs compares the two
  # sets over all code points, so change them together.
  defguardp is_control(cp) when cp <= 0x1F or cp in 0x7F..0x9F

  defguardp is_invisible(cp)
            when cp in [0x00AD, 0x034F, 0x061C, 0x3164, 0xFEFF, 0xFFA0] or
                   cp in 0x115F..0x1160 or cp in 0x17B4..0x17B5 or cp in 0x180B..0x180F or
                   cp in 0x200B..0x200F or cp in 0x202A..0x202E or cp in 0x2060..0x206F or
                   cp in 0xFE00..0xFE0F or cp in 0xFFF0..0xFFF8 or cp in 0x1BCA0..0x1BCA3 or
                   cp in 0x1D173..0x1D17A or cp in 0xE0000..0xE0FFF

  @derive {Inspect, only: [:name, :groups]}
  defstruct name: nil, groups: [], allow: [], deny: []

  @type t :: %__MODULE__{
          name: String.t(),
          groups: [String.t()],
          allow: [String.t()],
          deny: [String.t()]
        }

  @typedoc "Why a name or a group is refused. It has no part of the input."
  @type text_fault ::
          :too_long | :invalid_utf8 | :blank | :control_character | :invisible_character

  @type reason ::
          :not_a_map
          | :not_a_role
          | :bad_keys
          | :bad_name
          | :bad_groups
          | {:bad_name | :bad_groups, text_fault()}
          | :bad_allow
          | :bad_deny
          | {:bad_filter, :allow | :deny, Topic.reason()}

  @doc """
  Builds a role from a map with the string keys `name`, `groups`, `allow` and
  `deny`. It never raises and never creates atoms from the input.
  """
  @spec new(term()) :: {:ok, t()} | {:error, reason()}
  def new(map) when is_map(map) do
    with :ok <- check_keys(map) do
      check(%__MODULE__{
        name: map["name"],
        groups: map["groups"],
        allow: map["allow"],
        deny: map["deny"]
      })
    end
  end

  def new(_other), do: {:error, :not_a_map}

  @doc """
  Checks the content of a role struct. This is the one validation that `new/1`,
  `MqttLens.Authz.compile/2` and `valid?/1` use. Returns `{:ok, role}` or an
  error. It never raises.
  """
  @spec check(term()) :: {:ok, t()} | {:error, reason()}
  def check(role),
    do: if(is_struct(role, __MODULE__), do: check_fields(role), else: {:error, :not_a_role})

  defp check_fields(%{name: name, groups: groups, allow: allow, deny: deny} = role) do
    with :ok <- name(name),
         :ok <- groups(groups),
         {:ok, _allow} <- filters(allow, :allow, :bad_allow),
         {:ok, _deny} <- filters(deny, :deny, :bad_deny) do
      {:ok, role}
    end
  end

  defp check_fields(_other), do: {:error, :not_a_role}

  defp check_keys(map) do
    if map |> Map.keys() |> Enum.sort() == @keys, do: :ok, else: {:error, :bad_keys}
  end

  defp name(name) when is_binary(name), do: texts([name], :bad_name)
  defp name(_other), do: {:error, :bad_name}

  defp groups(list) do
    with {:ok, groups} <- strings(list, :bad_groups), do: texts(groups, :bad_groups)
  end

  defp texts(texts, error) do
    case Enum.find_value(texts, &text_fault/1) do
      nil -> :ok
      fault -> {:error, {error, fault}}
    end
  end

  # The length comes first, so that a very long value is not read.
  defp text_fault(text) do
    cond do
      byte_size(text) > @max_text_bytes -> :too_long
      not String.valid?(text) -> :invalid_utf8
      # String.trim/1 keeps the no-break spaces, so it is not enough here.
      Regex.match?(~r/\A[\s\p{Z}]*\z/u, text) -> :blank
      true -> text |> String.to_charlist() |> Enum.find_value(&char_fault/1)
    end
  end

  defp char_fault(cp) when is_control(cp), do: :control_character
  defp char_fault(cp) when is_invisible(cp), do: :invisible_character
  defp char_fault(_cp), do: nil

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
