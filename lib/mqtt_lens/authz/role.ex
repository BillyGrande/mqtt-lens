defmodule MqttLens.Authz.Role do
  @moduledoc """
  A role: a name, the groups it applies to, allow and deny topic filters for
  reading, and publish topic filters.

  `publish` is optional. It gives no read access, and `allow` gives no permission
  to send. It has at most 32 filters with the rules of
  `MqttLens.Authz.Topic.validate_publish_filter/1`. Sending is not in the app.

  `new/1` checks every read filter with `MqttLens.Authz.Topic.validate_filter/1`.
  `MqttLens.Authz.Topic.matches?/2` does not validate, so an invalid deny
  filter would match nothing and the deny would fail open.

  A name and each group must be valid UTF-8 of at most 256 bytes, not blank,
  and with no control, bidi or invisible character. `inspect/1` shows the name
  and the groups only, so that a log or an error text has no filter.
  """

  alias MqttLens.Authz.Topic

  @keys ["allow", "deny", "groups", "name"]
  @optional_keys ["publish"]
  @max_publish_filters 32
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
  defstruct name: nil, groups: [], allow: [], deny: [], publish: []

  @type t :: %__MODULE__{
          name: String.t(),
          groups: [String.t()],
          allow: [String.t()],
          deny: [String.t()],
          publish: [String.t()]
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
          | :bad_publish
          | {:bad_filter, :publish, Topic.publish_reason()}
          | {:too_many_filters, :publish}

  @doc """
  Builds a role from a map with the string keys `name`, `groups`, `allow`,
  `deny` and the optional `publish` (default `[]`). It never raises and never
  creates atoms from the input.
  """
  @spec new(term()) :: {:ok, t()} | {:error, reason()}
  def new(map) when is_map(map) do
    with :ok <- check_keys(map) do
      check(%__MODULE__{
        name: map["name"],
        groups: map["groups"],
        allow: map["allow"],
        deny: map["deny"],
        publish: Map.get(map, "publish", [])
      })
    end
  end

  def new(_other), do: {:error, :not_a_map}

  @doc """
  Checks the content of a role struct. This is the one validation that `new/1`
  and `applied/2` use. Returns `{:ok, role}` or an
  error. It never raises.
  """
  @spec check(term()) :: {:ok, t()} | {:error, reason()}
  def check(role),
    do: if(is_struct(role, __MODULE__), do: check_fields(role), else: {:error, :not_a_role})

  @doc """
  Returns the roles that apply to the user groups, in the order of the list. A
  role applies when one of its groups equals one of the user groups.

  It fails closed: if any role is invalid, or the user groups are not a list of
  strings, no role applies. This is the one source for the read scope and for the
  permission to send. It returns roles only, never a compiled permission.
  """
  @spec applied(term(), term()) :: [t()]
  def applied(roles, user_groups) do
    if binaries?(user_groups) and valid_roles?(roles) do
      Enum.filter(roles, fn %__MODULE__{groups: groups} ->
        Enum.any?(groups, &(&1 in user_groups))
      end)
    else
      []
    end
  end

  defp binaries?([]), do: true
  defp binaries?([item | rest]) when is_binary(item), do: binaries?(rest)
  defp binaries?(_other), do: false

  defp valid_roles?(roles) do
    roles == [] or
      (match?([_ | _], roles) and match?({:ok, _}, check(hd(roles))) and
         valid_roles?(tl(roles)))
  end

  defp check_fields(
         %{name: name, groups: groups, allow: allow, deny: deny, publish: publish} = role
       ) do
    with :ok <- name(name),
         :ok <- groups(groups),
         {:ok, _allow} <- filters(allow, :allow, :bad_allow),
         {:ok, _deny} <- filters(deny, :deny, :bad_deny),
         :ok <- publish_filters(publish) do
      {:ok, role}
    end
  end

  defp check_fields(_other), do: {:error, :not_a_role}

  defp check_keys(map) do
    keys = Map.keys(map) -- @optional_keys
    if Enum.sort(keys) == @keys, do: :ok, else: {:error, :bad_keys}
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

  defp publish_filters(list) do
    with {:ok, list} <- strings(list, :bad_publish),
         :ok <- check_count(list) do
      validate_all(list, :publish)
    end
  end

  defp check_count(list) do
    if length(list) > @max_publish_filters,
      do: {:error, {:too_many_filters, :publish}},
      else: :ok
  end

  defp validate_all([], _kind), do: :ok

  defp validate_all([filter | rest], kind) do
    case validate_one(filter, kind) do
      :ok -> validate_all(rest, kind)
      {:error, reason} -> {:error, {:bad_filter, kind, reason}}
    end
  end

  defp validate_one(filter, :publish), do: Topic.validate_publish_filter(filter)
  defp validate_one(filter, _kind), do: Topic.validate_filter(filter)

  defp strings(list, error), do: strings(list, error, [])

  defp strings([], _error, acc), do: {:ok, Enum.reverse(acc)}

  defp strings([item | rest], error, acc) when is_binary(item),
    do: strings(rest, error, [item | acc])

  defp strings(_other, error, _acc), do: {:error, error}
end
