defmodule MqttLens.Authz.RolePublishTest do
  @moduledoc """
  The key `publish` of a role (ml-orl.2).

  Spec: features/publish.md, rule P1.2. Contract under test:

    * `Role.new/1` accepts the optional string key `publish`, a list of topic
      filters. The default is `[]`. The struct field is `publish`.
    * A filter obeys `Topic.validate_filter/1`, has no `#`, has no `+` as the
      first level, and its first level does not start with `$`. A role has at most
      32 filters.
    * A value that is not a list of strings gives `{:error, :bad_publish}`. A bad
      filter gives `{:error, {:bad_filter, :publish, reason}}`, and `reason` is an
      atom. For a filter that `Topic.validate_filter/1` rejects it is the reason of
      that function. Too many filters give an error that names `publish`. No reason
      has a part of the input.
    * `Role.check/1` gives the same result for a struct that `Role.new/1` did not make.
    * `inspect/1` shows no `publish` filter. The rules of `allow` and `deny` stay.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Authz.Topic

  @base %{
    "name" => "tester",
    "groups" => ["/testers"],
    "allow" => ["lab/test/#"],
    "deny" => ["lab/test/secret/#"]
  }

  defp with_publish(value), do: Map.put(@base, "publish", value)

  # A struct that Role.new/1 did not check. struct!/2 raises when a field does not exist.
  defp raw_role(fields) do
    defaults = [name: "tester", groups: ["/testers"], allow: ["#"], deny: [], publish: []]
    struct!(Role, Keyword.merge(defaults, fields))
  end

  defp filters(count), do: for(i <- 1..count, do: "lab/test/#{i}/set")

  # new/1 and check/1 give the same error. Returns the reason.
  defp refused!(value) do
    label = inspect(value, limit: 5, printable_limit: 60)
    result = Role.new(with_publish(value))
    assert {:error, reason} = result, "#{label}: Role.new/1 accepts it"
    assert Role.check(raw_role(publish: value)) == result, "#{label}: check/1 does not agree"
    reason
  end

  describe "P1.2: a valid publish list" do
    test "the example of the spec, in the order of the list" do
      list = ["lab/test/+/set", "lab/test/a", "lab/other/+"]
      assert {:ok, role} = Role.new(with_publish(list))
      assert role.publish == list
      assert role.allow == @base["allow"]
      assert role.deny == @base["deny"]
      assert Role.check(role) == {:ok, role}
    end

    test "the key is optional and the default is an empty list" do
      assert {:ok, role} = Role.new(@base)
      assert role.publish == []
      assert Role.new(with_publish([])) == {:ok, role}
      assert struct(Role).publish == []
    end

    test "+ is permitted in each level but the first" do
      for filter <- ["a/+", "a/+/b", "a/+/+", "a/b/+", "/+", "/+/a"] do
        assert {:ok, %{publish: [^filter]}} = Role.new(with_publish([filter])), filter
      end
    end

    test "$ is permitted when the first level does not start with it" do
      for filter <- ["a/$b", "a$/b", "/$SYS", "a/$SYS/+"] do
        assert {:ok, %{publish: [^filter]}} = Role.new(with_publish([filter])), filter
      end
    end

    test "empty levels, spaces and letters that are not ASCII are permitted" do
      for filter <- ["/", "a//b", "a/", "a b/c", "Ομάδα/日"] do
        assert {:ok, %{publish: [^filter]}} = Role.new(with_publish([filter])), filter
      end
    end
  end

  describe "P1.2: a filter that breaks a rule" do
    test "a # is refused at each place" do
      for filter <- ["#", "a/#", "lab/test/#", "/#", "a/+/#"] do
        assert Topic.validate_filter(filter) == :ok
        assert {:bad_filter, :publish, reason} = refused!([filter])
        assert is_atom(reason)
      end
    end

    test "+ as the first level is refused" do
      for filter <- ["+", "+/a", "+/+", "+/test/set", "+/"] do
        assert Topic.validate_filter(filter) == :ok
        assert {:bad_filter, :publish, reason} = refused!([filter])
        assert is_atom(reason)
      end
    end

    test "a first level that starts with $ is refused" do
      for filter <- ["$SYS/broker", "$SYS", "$", "$share/group/a", "$a/+", "$/a"] do
        assert Topic.validate_filter(filter) == :ok
        assert {:bad_filter, :publish, reason} = refused!([filter])
        assert is_atom(reason)
      end
    end

    test "the three rules have three different reasons" do
      reasons = for filter <- ["a/#", "+/a", "$SYS/a"], do: refused!([filter])
      assert length(Enum.uniq(reasons)) == 3, inspect(reasons)
    end

    test "a filter that is not valid has the reason of Topic.validate_filter/1" do
      for filter <- [
            "",
            "a+",
            "a/+b",
            "a/#/b",
            "a#",
            <<"a/", 0xFF>>,
            <<"a/", 0, "/b">>,
            String.duplicate("a", 65_536)
          ] do
        assert {:error, reason} = Topic.validate_filter(filter)
        assert refused!([filter]) == {:bad_filter, :publish, reason}
      end
    end

    test "one bad filter is refused at each place of the list" do
      for bad <- ["a/#", "+/a", "$SYS/a", "a/+b"], index <- 0..2 do
        assert {:bad_filter, :publish, _} =
                 refused!(List.insert_at(["lab/a", "lab/b"], index, bad))
      end
    end

    test "a value that is not a list of strings" do
      for value <- [
            nil,
            false,
            true,
            1,
            "lab/test/a",
            :all,
            %{"a" => "b"},
            {"lab/a"},
            [nil],
            [1],
            [:a],
            [["lab/a"]],
            ["lab/a", 5],
            ["lab/a" | "lab/b"]
          ] do
        assert refused!(value) == :bad_publish, inspect(value)
      end
    end
  end

  describe "P1.2: at most 32 filters" do
    test "32 filters are accepted" do
      list = filters(32)
      assert {:ok, role} = Role.new(with_publish(list))
      assert role.publish == list
      assert Role.check(role) == {:ok, role}
    end

    test "33 filters are refused, also when they are equal" do
      for list <- [filters(33), List.duplicate("lab/test/a", 33), filters(1_000)] do
        assert inspect(refused!(list)) =~ "publish"
      end
    end

    test "the limit is for one role, not for all roles" do
      roles =
        for name <- ["a", "b"] do
          assert {:ok, role} = Role.new(%{with_publish(filters(32)) | "name" => name})
          role
        end

      assert Authz.roles_for_groups(roles, ["/testers"]) == ["a", "b"]
    end
  end

  describe "the other rules of a role stay" do
    test "allow and deny do not get the publish rules" do
      wide = ["#", "+/a", "$SYS/#"] ++ for(i <- 1..40, do: "x/#{i}")

      assert {:ok, role} =
               Role.new(%{with_publish(["lab/a"]) | "allow" => wide, "deny" => wide})

      assert role.allow == wide
      assert role.deny == wide
    end

    test "each other key is still refused, also with publish" do
      for key <- ["deny_publish", "Publish", "publish ", "retain", :publish] do
        assert Role.new(Map.put(@base, key, [])) == {:error, :bad_keys}, inspect(key)
        assert Role.new(Map.put(with_publish([]), key, [])) == {:error, :bad_keys}, inspect(key)
      end
    end

    test "publish does not replace a missing key" do
      for key <- ["name", "groups", "allow", "deny"] do
        assert Role.new(Map.delete(with_publish(["lab/a"]), key)) == {:error, :bad_keys}, key
      end
    end

    test "check/1 refuses a struct with no publish field" do
      assert Role.check(Map.delete(raw_role([]), :publish)) == {:error, :not_a_role}
    end

    test "inspect/1 and an error reason show no publish filter" do
      assert {:ok, role} = Role.new(with_publish(["publishtoken/a"]))
      text = inspect(role, limit: :infinity, printable_limit: :infinity)
      assert text =~ "tester"
      refute text =~ "publishtoken"

      many = for i <- 1..33, do: "publishtoken/#{i}"

      for value <- [["publishtoken/#"], ["+/publishtoken"], ["$publishtoken"], many] do
        refute inspect(refused!(value), limit: :infinity) =~ "publishtoken"
      end
    end
  end
end
