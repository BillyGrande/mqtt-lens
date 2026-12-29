defmodule MqttLens.Authz.PublishScopePropertyTest do
  @moduledoc """
  Property tests for the permission to send (ml-orl.2).

  Spec: features/publish.md, rules P1.3 to P1.6. `PublishScope.permits?/2` is compared
  with a simple reference that uses `MqttLens.Authz.TopicReference`. The contract is in
  `MqttLens.Authz.PublishScopeTest`. Each property has 1 000 runs, as the read scope.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role
  alias MqttLens.Authz.ScopeGenerators, as: Gen
  alias MqttLens.Authz.TopicGenerators
  alias MqttLens.Authz.TopicReference

  @runs 1_000

  # A small alphabet, so that a filter often matches a topic.
  defp levels(alphabet, max),
    do: StreamData.list_of(StreamData.member_of(alphabet), max_length: max)

  defp join_levels(first, rest) do
    {StreamData.member_of(first), rest}
    |> StreamData.tuple()
    |> StreamData.map(fn {first, rest} -> Enum.join([first | rest], "/") end)
  end

  defp topic do
    StreamData.frequency([
      {8, join_levels(["a", "a", "b", "b", "é"], levels(["a", "a", "b", "b", "", "$SYS"], 2))},
      {1, join_levels(["$SYS", "$a"], levels(["a", "b"], 2))},
      {1, Gen.topic()}
    ])
  end

  defp publish_filter,
    do: join_levels(["a", "a", "b", "b", "é"], levels(["a", "b", "", "+", "+", "+"], 2))

  defp deny_filter do
    StreamData.frequency([
      {3, publish_filter()},
      {4, StreamData.member_of(["a/#", "b/#", "é/#", "+", "+/a", "+/+", "a/b/#", "+/+/b"])},
      {1, Gen.filter()}
    ])
  end

  defp role_map(name) do
    {StreamData.list_of(Gen.group(), min_length: 1, max_length: 2),
     StreamData.list_of(Gen.filter(), max_length: 2),
     StreamData.list_of(deny_filter(), max_length: 2),
     StreamData.list_of(publish_filter(), max_length: 8)}
    |> StreamData.tuple()
    |> StreamData.map(fn {groups, allow, deny, publish} ->
      %{
        "name" => name,
        "groups" => groups,
        "allow" => allow,
        "deny" => deny,
        "publish" => publish
      }
    end)
  end

  defp role_maps do
    StreamData.bind(StreamData.integer(2..4), fn count ->
      1..count |> Enum.map(&role_map("role-#{&1}")) |> StreamData.fixed_list()
    end)
  end

  defp roles!(maps) do
    Enum.map(maps, fn map ->
      assert {:ok, role} = Role.new(map)
      role
    end)
  end

  defp reference(maps, groups, topic) do
    applied = Enum.filter(maps, fn map -> Enum.any?(map["groups"], &(&1 in groups)) end)
    matches? = fn key -> Enum.any?(applied, &any_match?(&1[key], topic)) end
    TopicReference.valid_topic?(topic) and matches?.("publish") and not matches?.("deny")
  end

  defp any_match?(filters, topic), do: Enum.any?(filters, &TopicReference.matches?(&1, topic))

  test "the generators give permitted topics and topics that only a deny stops" do
    samples =
      {role_maps(), Gen.user_groups(), topic()} |> StreamData.tuple() |> Enum.take(2_000)

    without_deny = fn maps -> Enum.map(maps, &Map.put(&1, "deny", [])) end
    permitted = Enum.count(samples, fn {maps, groups, t} -> reference(maps, groups, t) end)

    denied =
      Enum.count(samples, fn {maps, groups, t} ->
        reference(without_deny.(maps), groups, t) and not reference(maps, groups, t)
      end)

    assert permitted >= 100, "only #{permitted} of 2000 samples are permitted"
    assert denied >= 100, "only #{denied} of 2000 samples have a deny that wins"
  end

  property "permits?/2 agrees with the reference" do
    check all(
            maps <- role_maps(),
            groups <- Gen.user_groups(),
            topic <- topic(),
            max_runs: @runs
          ) do
      scope = maps |> roles!() |> PublishScope.compile(groups)

      assert PublishScope.permits?(scope, topic) == reference(maps, groups, topic),
             "roles #{inspect(maps)} groups #{inspect(groups)} topic #{inspect(topic)}"
    end
  end

  property "a deny of any applied role wins, at each place in the list" do
    check all(
            maps <- role_maps(),
            groups <- Gen.user_groups(),
            topic <- topic(),
            index <- StreamData.integer(0..5),
            max_runs: @runs
          ) do
      sender = %{"name" => "s", "groups" => ["/s"], "allow" => ["#"], "deny" => []}
      sender = Map.put(sender, "publish", if(topic =~ ~r/\A\$/, do: [], else: [topic]))
      denier = %{"name" => "d", "groups" => ["/d"], "allow" => ["#"], "deny" => [topic]}
      roles = roles!(List.insert_at([sender | maps], index, denier))

      refute PublishScope.permits?(PublishScope.compile(roles, ["/s", "/d" | groups]), topic)
    end
  end

  property "publish never changes visible?/2" do
    check all(
            maps <- role_maps(),
            groups <- Gen.user_groups(),
            topic <- topic(),
            max_runs: @runs
          ) do
      with_publish = maps |> roles!() |> Authz.compile(groups)
      without = maps |> Enum.map(&Map.delete(&1, "publish")) |> roles!() |> Authz.compile(groups)

      assert Authz.visible?(with_publish, topic) == Authz.visible?(without, topic)
      assert Map.delete(with_publish, :checked) == Map.delete(without, :checked)
    end
  end

  property "allow never changes permits?/2" do
    check all(
            maps <- role_maps(),
            groups <- Gen.user_groups(),
            topic <- topic(),
            max_runs: @runs
          ) do
      wide = Enum.map(maps, &Map.put(&1, "allow", ["#", "$SYS/#", topic]))
      none = Enum.map(maps, &Map.put(&1, "allow", []))

      assert wide |> roles!() |> PublishScope.compile(groups) |> PublishScope.permits?(topic) ==
               none |> roles!() |> PublishScope.compile(groups) |> PublishScope.permits?(topic)
    end
  end

  property "a value that is not a topic name with no $ at the start is never permitted" do
    check all(
            maps <- role_maps(),
            value <-
              StreamData.one_of([
                TopicGenerators.any_binary(),
                TopicGenerators.non_binary_term(),
                publish_filter(),
                StreamData.map(topic(), &("$" <> &1))
              ]),
            max_runs: @runs
          ) do
      scope = maps |> roles!() |> PublishScope.compile(Gen.group_names())
      topic? = is_binary(value) and TopicReference.valid_topic?(value)

      unless topic? and not String.starts_with?(value, "$") do
        assert PublishScope.permits?(scope, value) == false, inspect(value)
      end
    end
  end

  property "one role with a bad publish element stops each permission" do
    check all(
            maps <- role_maps(),
            bad <-
              StreamData.one_of([
                Gen.bad_filter_element(),
                StreamData.map(publish_filter(), &(&1 <> "/#")),
                StreamData.map(publish_filter(), &("+/" <> &1)),
                StreamData.map(publish_filter(), &("$" <> &1))
              ]),
            index <- StreamData.integer(0..4),
            topic <- topic(),
            max_runs: @runs
          ) do
      fields = [name: "bad", groups: ["/not-applied"], allow: [], deny: [], publish: ["a", bad]]
      roles = List.insert_at(roles!(maps), index, struct!(Role, fields))
      scope = PublishScope.compile(roles, Gen.group_names())

      assert PublishScope.permits?(scope, topic) == false, inspect(bad)
    end
  end
end
