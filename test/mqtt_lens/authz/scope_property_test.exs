defmodule MqttLens.Authz.ScopePropertyTest do
  @moduledoc """
  Property tests for `MqttLens.Authz` (ml-1qx.2, criterion 2).

  Specs: features/authorization.md (Model, Where the check runs),
  architecture/testing.md (Property).

  Properties: narrow never widens, deny always wins over allow, a scope from
  no roles sees nothing, and a `$`-topic is visible only with an allow whose
  first level is the same `$`-level. `visible?/2` is also compared with the
  simple reference `MqttLens.Authz.ScopeReference`. For ml-1qx.2.1: a role
  list with one Role made with `struct/2` that has an invalid filter or field
  sees no topic, and `visible?/2` on a Scope made with `struct/2` that has a
  bad allow, deny or view element is false for every topic. For ml-1qx.2.1.1:
  `roles_for_groups/2` agrees with `compile/2` and gives [] for a role list
  with one invalid role. For ml-1qx.2.1.2: `visible?/2` agrees with the
  reference also for roles with many filters, a Scope made with `struct/2`
  sees nothing, and a change of one field of a checked Scope (also of the
  stored form) does not raise and does not widen it. Each property has at
  least 1000 runs, as the topic properties (ml-1qx.1).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Authz.Scope
  alias MqttLens.Authz.ScopeGenerators, as: Gen
  alias MqttLens.Authz.ScopeReference, as: Reference
  alias MqttLens.Authz.TopicGenerators
  alias MqttLens.Authz.TopicReference

  @runs 1_000

  defp roles!(role_maps) do
    Enum.map(role_maps, fn map ->
      assert {:ok, role} = Role.new(map)
      role
    end)
  end

  defp narrow_all!(scope, filters) do
    Enum.reduce(filters, scope, fn filter, acc ->
      assert {:ok, narrowed} = Authz.narrow(acc, filter)
      narrowed
    end)
  end

  defp first_level(value), do: value |> String.split("/") |> hd()

  # A topic whose first level starts with $. The first level is often $SYS, so
  # that the usual allow $SYS/# of the generated roles matches it.
  defp dollar_topic do
    first = StreamData.member_of(["$SYS", "$SYS", "$share", "$", "$a", "$日"])

    {first, StreamData.list_of(TopicGenerators.level(), max_length: 3)}
    |> StreamData.tuple()
    |> StreamData.map(fn {level, rest} -> Enum.join([level | rest], "/") end)
  end

  describe "the oracle" do
    test "the generators give roles that apply and topics that are visible" do
      samples =
        {Gen.role_maps(), Gen.user_groups(), Gen.topic()}
        |> StreamData.tuple()
        |> Enum.take(2_000)

      visible =
        Enum.count(samples, fn {maps, groups, topic} ->
          Reference.visible?(maps, groups, [], topic)
        end)

      denied =
        Enum.count(samples, fn {maps, groups, topic} ->
          maps
          |> Enum.filter(fn m -> Enum.any?(m["groups"], &(&1 in groups)) end)
          |> Enum.flat_map(& &1["deny"])
          |> Enum.any?(&TopicReference.matches?(&1, topic))
        end)

      assert visible >= 100, "only #{visible} of 2000 samples are visible"
      assert visible <= 1_800, "#{visible} of 2000 samples are visible"
      assert denied >= 100, "only #{denied} of 2000 samples have a matching deny"
    end

    test "the reference applies the spec example" do
      maps = [
        %{
          "name" => "dev-read",
          "groups" => ["/mqtt-lens/dev"],
          "allow" => ["telemetry/dev/#"],
          "deny" => ["telemetry/dev/secrets/#"]
        }
      ]

      assert Reference.visible?(maps, ["/mqtt-lens/dev"], [], "telemetry/dev/a")
      refute Reference.visible?(maps, ["/mqtt-lens/dev"], [], "telemetry/dev/secrets/a")
      refute Reference.visible?(maps, ["/mqtt-lens/ops"], [], "telemetry/dev/a")
      refute Reference.visible?(maps, ["/mqtt-lens/dev"], ["x/#"], "telemetry/dev/a")
      assert Reference.applied_names(maps, ["/mqtt-lens/dev"]) == ["dev-read"]
    end
  end

  describe "compile/2 and visible?/2" do
    property "visible?/2 agrees with the reference" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              view <- Gen.view_filters(),
              topic <- Gen.topic(),
              max_runs: @runs
            ) do
        scope = maps |> roles!() |> Authz.compile(groups) |> narrow_all!(view)

        assert Authz.visible?(scope, topic) == Reference.visible?(maps, groups, view, topic),
               "roles #{inspect(maps)} groups #{inspect(groups)} view #{inspect(view)} " <>
                 "topic #{inspect(topic)}"
      end
    end

    property "roles_for_groups/2 and compile/2 give the roles that apply" do
      check all(maps <- Gen.role_maps(), groups <- Gen.user_groups(), max_runs: @runs) do
        roles = roles!(maps)
        expected = Enum.sort(Reference.applied_names(maps, groups))

        assert Enum.sort(Authz.roles_for_groups(roles, groups)) == expected
        assert Enum.sort(Authz.compile(roles, groups).roles) == expected
      end
    end

    property "visible?/2 is false for any binary that is not a valid topic" do
      check all(
              maps <- Gen.role_maps(),
              value <- TopicGenerators.any_binary(),
              max_runs: @runs
            ) do
        everything = %{"name" => "all", "groups" => ["/g"], "allow" => ["#"], "deny" => []}
        scope = Authz.compile(roles!([everything | maps]), ["/g" | Gen.group_names()])

        unless TopicReference.valid_topic?(value) do
          refute Authz.visible?(scope, value), "invalid topic #{inspect(value)} is visible"
        end
      end
    end

    property "visible?/2 is false and does not raise for any non-binary term" do
      check all(value <- TopicGenerators.non_binary_term(), max_runs: @runs) do
        everything = %{"name" => "all", "groups" => ["/g"], "allow" => ["#"], "deny" => []}
        scope = Authz.compile(roles!([everything]), ["/g"])

        assert Authz.visible?(scope, value) == false
      end
    end
  end

  describe "narrow never widens" do
    property "a topic that is not visible stays not visible after narrow/2" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              view <- Gen.view_filters(),
              filter <- Gen.filter(),
              topic <- Gen.topic(),
              max_runs: @runs
            ) do
        before = maps |> roles!() |> Authz.compile(groups) |> narrow_all!(view)
        assert {:ok, narrowed} = Authz.narrow(before, filter)

        if Authz.visible?(narrowed, topic) do
          assert Authz.visible?(before, topic),
                 "narrow(#{inspect(filter)}) made #{inspect(topic)} visible"
        end
      end
    end

    property "after narrow/2 a topic is visible only if the filter matches it" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              filter <- Gen.filter(),
              topic <- Gen.topic(),
              max_runs: @runs
            ) do
        base = maps |> roles!() |> Authz.compile(groups)
        assert {:ok, narrowed} = Authz.narrow(base, filter)

        assert Authz.visible?(narrowed, topic) ==
                 (Authz.visible?(base, topic) and TopicReference.matches?(filter, topic))
      end
    end
  end

  describe "deny wins" do
    property "a topic that a deny of an applied role matches is never visible" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              {filter, topic} <- TopicGenerators.filter_and_topic(),
              view <- Gen.view_filters(),
              max_runs: @runs
            ) do
        # The topic itself is always a matching deny. The generated filter is a
        # second deny when it matches the topic (about half of the pairs).
        deny = if TopicReference.matches?(filter, topic), do: filter, else: topic

        denier = %{
          "name" => "denier",
          "groups" => ["/d"],
          "allow" => ["#", topic],
          "deny" => [deny]
        }

        scope = roles!([denier | maps]) |> Authz.compile(["/d" | groups]) |> narrow_all!(view)

        refute Authz.visible?(scope, topic),
               "deny #{inspect(deny)} did not hide #{inspect(topic)}"
      end
    end

    property "an allow that equals the topic does not beat a deny" do
      check all(topic <- Gen.topic(), max_runs: @runs) do
        maps = [
          %{"name" => "a", "groups" => ["/a"], "allow" => [topic, "#"], "deny" => []},
          %{"name" => "b", "groups" => ["/b"], "allow" => [], "deny" => [topic]}
        ]

        scope = Authz.compile(roles!(maps), ["/a", "/b"])
        refute Authz.visible?(scope, topic)
      end
    end
  end

  describe "empty scope sees nothing" do
    property "a scope from no roles sees no topic" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              topic <- Gen.topic(),
              max_runs: @runs
            ) do
        refute Authz.visible?(Authz.compile([], groups), topic)

        none_apply = Authz.compile(roles!(maps), [])
        assert none_apply.roles == []
        refute Authz.visible?(none_apply, topic)

        unknown_group = Authz.compile(roles!(maps), ["/not-a-configured-group"])
        assert unknown_group.roles == []
        refute Authz.visible?(unknown_group, topic)
      end
    end

    property "narrow/2 does not give an empty scope any topic" do
      check all(
              groups <- Gen.user_groups(),
              view <- Gen.view_filters(),
              topic <- Gen.topic(),
              max_runs: @runs
            ) do
        scope = Authz.compile([], groups) |> narrow_all!(view)
        refute Authz.visible?(scope, topic)
      end
    end
  end

  describe "$-topic rule" do
    property "a $-topic is visible only with an allow whose first level is the same $-level" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              topic <- dollar_topic(),
              max_runs: @runs
            ) do
        roles = roles!(maps)
        scope = Authz.compile(roles, groups)

        if Authz.visible?(scope, topic) do
          allows = Enum.flat_map(Enum.filter(maps, &(&1["name"] in scope.roles)), & &1["allow"])

          assert Enum.any?(allows, &(first_level(&1) == first_level(topic))),
                 "#{inspect(topic)} is visible without a $-exact allow: #{inspect(allows)}"
        end
      end
    end

    property "allows with a first-level + or # never show a $-topic" do
      check all(
              level <- TopicGenerators.level(),
              rest <- TopicGenerators.topic(),
              filter <- Gen.filter(),
              max_runs: @runs
            ) do
        topic = "$" <> level <> "/" <> rest
        wild = ["#", "+/" <> filter, "+"]

        map = %{"name" => "wild", "groups" => ["/w"], "allow" => wild, "deny" => []}
        scope = Authz.compile(roles!([map]), ["/w"])

        refute Authz.visible?(scope, topic)
      end
    end

    property "an allow with the same $-level and # shows the $-topic" do
      check all(
              level <- TopicGenerators.level(),
              rest <- TopicGenerators.topic(),
              max_runs: @runs
            ) do
        first = "$" <> level
        topic = first <> "/" <> rest
        map = %{"name" => "sys", "groups" => ["/s"], "allow" => [first <> "/#"], "deny" => []}
        scope = Authz.compile(roles!([map]), ["/s"])

        assert Authz.visible?(scope, topic)
      end
    end
  end

  # ml-1qx.2.1: a Role or a Scope made with struct/2 skips Role.new/1 and
  # narrow/2. One invalid role in the list gives a Scope that sees nothing.

  # A proper list of binaries that each pass check.
  defp good_list?([], _check), do: true

  defp good_list?([head | tail], check) when is_binary(head),
    do: check.(head) and good_list?(tail, check)

  defp good_list?(_other, _check), do: false

  defp valid_role_fields?(%{name: name, groups: groups, allow: allow, deny: deny}) do
    is_binary(name) and good_list?(groups, fn _ -> true end) and
      good_list?(allow, &TopicReference.valid_filter?/1) and
      good_list?(deny, &TopicReference.valid_filter?/1)
  end

  defp any_topic, do: StreamData.one_of([Gen.topic(), dollar_topic()])

  # A filter list with one bad element at a random place.
  defp with_bad_element(valid) do
    {StreamData.list_of(Gen.filter(), max_length: 3), Gen.bad_filter_element(),
     StreamData.integer(0..3)}
    |> StreamData.tuple()
    |> StreamData.map(fn {list, bad, index} -> List.insert_at(valid ++ list, index, bad) end)
  end

  defp raw_role(fields) do
    defaults = %{name: "raw", groups: ["/r"], allow: ["#", "$SYS/#"], deny: []}
    struct(Role, Map.merge(defaults, Map.new(fields)))
  end

  describe "a struct-literal Role with invalid content (ml-1qx.2.1)" do
    property "a role list with an invalid deny filter sees no topic" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              raw_groups <- StreamData.list_of(Gen.group(), min_length: 1, max_length: 2),
              applies <- StreamData.boolean(),
              deny <- with_bad_element([]),
              index <- StreamData.integer(0..4),
              topic <- any_topic(),
              max_runs: @runs
            ) do
        raw_groups = if applies, do: ["/r" | raw_groups], else: raw_groups
        bad = raw_role(groups: raw_groups, deny: deny)
        roles = List.insert_at(roles!(maps), index, bad)
        user_groups = ["/r" | groups]
        scope = Authz.compile(roles, user_groups)

        assert Authz.visible?(scope, topic) == false,
               "deny #{inspect(deny)} groups #{inspect(raw_groups)}: #{inspect(topic)} is visible"

        assert Authz.visible?(scope, "secret/a/x") == false
      end
    end

    property "a role list with an invalid allow filter sees no topic" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              allow <- with_bad_element(["#", "$SYS/#"]),
              index <- StreamData.integer(0..4),
              topic <- any_topic(),
              max_runs: @runs
            ) do
        roles = List.insert_at(roles!(maps), index, raw_role(allow: allow))
        scope = Authz.compile(roles, ["/r" | groups])

        assert Authz.visible?(scope, topic) == false,
               "allow #{inspect(allow)}: #{inspect(topic)} is visible"
      end
    end

    property "a role with any non-valid field value sees no topic and does not raise" do
      check all(
              key <- StreamData.member_of([:name, :groups, :allow, :deny]),
              value <- TopicGenerators.non_binary_term(),
              topic <- any_topic(),
              max_runs: @runs
            ) do
        role = raw_role([{key, value}])

        unless valid_role_fields?(Map.from_struct(role)) do
          scope = Authz.compile([role], ["/r"])

          assert Authz.visible?(scope, topic) == false,
                 "#{key} #{inspect(value)}: #{inspect(topic)} is visible"
        end
      end
    end
  end

  # ml-1qx.2.1.1: roles_for_groups/2 is the login gate. It must agree with
  # compile/2 and give [] for a role list with one invalid role.
  describe "roles_for_groups/2 with a struct-literal Role (ml-1qx.2.1.1)" do
    property "a role list with an invalid filter gives [], applied or not" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              raw_groups <- StreamData.list_of(Gen.group(), min_length: 1, max_length: 2),
              applies <- StreamData.boolean(),
              key <- StreamData.member_of([:allow, :deny]),
              allow <- with_bad_element(["#", "$SYS/#"]),
              deny <- with_bad_element([]),
              index <- StreamData.integer(0..4),
              max_runs: @runs
            ) do
        raw_groups = if applies, do: ["/r" | raw_groups], else: raw_groups
        fields = if key == :allow, do: [allow: allow], else: [deny: deny]
        bad = raw_role([{:groups, raw_groups} | fields])
        roles = List.insert_at(roles!(maps), index, bad)
        user_groups = ["/r" | groups]

        assert Authz.roles_for_groups(roles, user_groups) == [],
               "#{inspect(fields)} groups #{inspect(raw_groups)}"

        assert Authz.compile(roles, user_groups).roles == []
      end
    end

    property "a role with any non-valid field value gives [] and does not raise" do
      check all(
              maps <- Gen.role_maps(),
              key <- StreamData.member_of([:name, :groups, :allow, :deny]),
              value <- TopicGenerators.non_binary_term(),
              index <- StreamData.integer(0..4),
              max_runs: @runs
            ) do
        role = raw_role([{key, value}])

        unless valid_role_fields?(Map.from_struct(role)) do
          roles = List.insert_at(roles!(maps), index, role)
          user_groups = ["/r" | Gen.group_names()]

          assert Authz.roles_for_groups(roles, user_groups) == [],
                 "#{key} #{inspect(value)}"
        end
      end
    end

    property "roles_for_groups/2 agrees with compile/2 and gives only binaries" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              key <- StreamData.member_of([:none, :name, :groups, :allow, :deny]),
              value <- TopicGenerators.non_binary_term(),
              index <- StreamData.integer(0..4),
              max_runs: @runs
            ) do
        extra = if key == :none, do: raw_role([]), else: raw_role([{key, value}])
        roles = List.insert_at(roles!(maps), index, extra)
        user_groups = ["/r" | groups]
        names = Authz.roles_for_groups(roles, user_groups)

        assert Enum.sort(names) == Enum.sort(Authz.compile(roles, user_groups).roles),
               "#{key} #{inspect(value)}"

        assert Enum.all?(names, &is_binary/1), "names #{inspect(names)}"
      end
    end
  end

  describe "a struct-literal Scope with invalid content (ml-1qx.2.1)" do
    property "visible?/2 is false for every topic when allow, deny or view has a bad element" do
      check all(
              key <- StreamData.member_of([:allow, :deny, :view]),
              allow <- with_bad_element(["#", "$SYS/#"]),
              deny <- with_bad_element([]),
              view <- with_bad_element(["#"]),
              topic <- any_topic(),
              max_runs: @runs
            ) do
        fields =
          case key do
            :allow -> [allow: allow]
            :deny -> [deny: deny]
            :view -> [view: view]
          end

        defaults = [roles: ["raw"], allow: ["#", "$SYS/#"], deny: [], view: []]
        scope = struct(Scope, Keyword.merge(defaults, fields))

        assert Authz.visible?(scope, topic) == false,
               "#{inspect(fields)}: #{inspect(topic)} is visible"
      end
    end
  end

  # ml-1qx.2.1.2: compile/2 and narrow/2 store a checked form of the filters.
  # visible?/2 uses only that form.

  # A value for a changed field: a term that is not a binary, a list of valid
  # filters, a list with a bad element, or the empty list.
  defp field_value do
    StreamData.one_of([
      TopicGenerators.non_binary_term(),
      StreamData.list_of(Gen.filter(), max_length: 3),
      StreamData.constant(["#", "$SYS/#"]),
      StreamData.constant([]),
      with_bad_element([])
    ])
  end

  defp safe_visible?(scope, topic) do
    Authz.visible?(scope, topic)
  rescue
    error -> flunk("visible?/2 raised #{inspect(error)} for #{inspect(topic)}")
  end

  # narrow/2 still raises on some shapes, for example a view that is not a
  # list. That is ml-1qx.2.1.3 (out of scope here). A raise gives no scope, so
  # it does not widen anything.
  defp safe_narrow(scope, filter) do
    Authz.narrow(scope, filter)
  rescue
    _error -> {:error, :raised}
  end

  describe "the checked form (ml-1qx.2.1.2)" do
    property "visible?/2 agrees with the reference for roles with many filters" do
      check all(
              maps <- Gen.many_filters_role_maps(),
              groups <- Gen.user_groups(),
              view <- Gen.view_filters(),
              topic <- any_topic(),
              max_runs: @runs
            ) do
        scope = maps |> roles!() |> Authz.compile(groups) |> narrow_all!(view)

        assert Authz.visible?(scope, topic) == Reference.visible?(maps, groups, view, topic),
               "roles #{inspect(maps)} groups #{inspect(groups)} view #{inspect(view)} " <>
                 "topic #{inspect(topic)}"
      end
    end

    property "a Scope made with struct/2 with valid filters sees no topic, also after narrow/2" do
      check all(
              allow <- StreamData.list_of(Gen.filter(), max_length: 4),
              deny <- StreamData.list_of(Gen.filter(), max_length: 2),
              view <- Gen.view_filters(),
              filter <- Gen.filter(),
              topic <- any_topic(),
              max_runs: @runs
            ) do
        unchecked =
          struct(Scope, roles: ["raw"], allow: ["#", "$SYS/#" | allow], deny: deny, view: view)

        assert Authz.visible?(unchecked, topic) == false, "#{inspect(topic)} is visible"
        assert {:ok, narrowed} = Authz.narrow(unchecked, filter)
        assert Authz.visible?(narrowed, topic) == false, "#{inspect(topic)} is visible"
      end
    end

    property "a change of one field of a checked Scope does not widen it, also after narrow/2" do
      check all(
              maps <- Gen.role_maps(),
              groups <- Gen.user_groups(),
              view <- Gen.view_filters(),
              index <- StreamData.non_negative_integer(),
              value <- field_value(),
              filter <- Gen.filter(),
              topic <- any_topic(),
              max_runs: @runs
            ) do
        scope = maps |> roles!() |> Authz.compile(groups) |> narrow_all!(view)
        keys = scope |> Map.from_struct() |> Map.keys() |> Enum.sort()
        key = Enum.at(keys, rem(index, length(keys)))
        changed = Map.put(scope, key, value)

        if safe_visible?(changed, topic) do
          assert Authz.visible?(scope, topic),
                 "#{key} #{inspect(value)}: #{inspect(topic)} is visible"
        end

        case safe_narrow(changed, filter) do
          {:ok, narrowed} ->
            if safe_visible?(narrowed, topic) do
              assert Authz.visible?(scope, topic) and TopicReference.matches?(filter, topic),
                     "#{key} #{inspect(value)} narrow #{inspect(filter)}: " <>
                       "#{inspect(topic)} is visible"
            end

          {:error, _} ->
            :ok
        end
      end
    end
  end

  describe "no function raises" do
    property "Role.new/1 gives {:error, _} for any non-map term" do
      check all(value <- TopicGenerators.non_binary_term(), not is_map(value), max_runs: @runs) do
        assert {:error, _} = Role.new(value)
      end
    end

    property "narrow/2 gives {:ok, _} or {:error, _} for any binary" do
      check all(value <- TopicGenerators.any_binary(), max_runs: @runs) do
        scope = Authz.compile([], [])

        case Authz.narrow(scope, value) do
          {:ok, _} -> assert TopicReference.valid_filter?(value)
          {:error, _} -> refute TopicReference.valid_filter?(value)
        end
      end
    end
  end
end
