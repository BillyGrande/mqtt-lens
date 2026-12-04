defmodule MqttLens.AuthzTest do
  @moduledoc """
  Unit tests for `MqttLens.Authz`, `MqttLens.Authz.Role` and
  `MqttLens.Authz.Scope` (ml-1qx.2, criteria 1 and 3).

  Specs: features/authorization.md (Model, Topic matcher (as built), Where the
  check runs), architecture/testing.md (Unit).

  `Topic.matches?/2` does not validate its input. An invalid deny filter can
  match nothing, so the deny fails open. Thus these tests prove that
  `Role.new/1` and `Authz.narrow/2` reject every invalid filter and that
  `Authz.visible?/2` returns false for every invalid topic.

  The tests do not use `%Scope{}` or `%Role{}` literals. They use
  `is_struct/2` and `struct/1`, so that each test fails alone at run time
  while a module is missing.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Authz.Scope

  @dev "/mqtt-lens/dev"
  @ops "/mqtt-lens/ops"

  @dev_role %{
    "name" => "dev-read",
    "groups" => [@dev],
    "allow" => ["telemetry/dev/#", "events/dev/#"],
    "deny" => ["events/dev/secrets/#"]
  }

  @ops_role %{
    "name" => "ops-read-all",
    "groups" => [@ops],
    "allow" => ["#"],
    "deny" => []
  }

  @sys_role %{
    "name" => "sys-read",
    "groups" => [@ops],
    "allow" => ["$SYS/#"],
    "deny" => []
  }

  # One invalid filter for each reason of Topic.validate_filter/1 (except
  # :not_a_binary, see @non_binaries).
  @invalid_filters [
    {"empty", ""},
    {"too long", String.duplicate("a", 65_536)},
    {"invalid UTF-8", <<"a/", 0xFF>>},
    {"cut UTF-8", <<"a/", 0xC3>>},
    {"U+0000", <<"a/", 0, "/b">>},
    {"misplaced + (a+)", "a+"},
    {"misplaced + (a/+b)", "a/+b"},
    {"misplaced # (not last)", "a/#/b"},
    {"misplaced # (a#)", "a#"},
    {"misplaced # (#a)", "#a"}
  ]

  # One invalid topic for each reason of Topic.validate_topic/1 (except
  # :not_a_binary). Each one matches the filter # if nobody validates it.
  @invalid_topics [
    {"empty", ""},
    {"too long", String.duplicate("a", 65_536)},
    {"invalid UTF-8", <<"a/", 0xFF>>},
    {"U+0000", <<"a/", 0, "/b">>},
    {"wildcard +", "a/+"},
    {"wildcard #", "a/#"},
    {"bare #", "#"},
    {"bare +", "+"}
  ]

  @non_binaries [nil, 1, 1.5, :a, :"a/#", ~c"a/#", ["a/#"], {"a/#"}, %{"a" => "#"}]

  defp role!(map) do
    assert {:ok, role} = Role.new(map)
    role
  end

  defp scope(role_maps, groups), do: Authz.compile(Enum.map(role_maps, &role!/1), groups)

  defp narrow!(scope, filter) do
    assert {:ok, narrowed} = Authz.narrow(scope, filter)
    narrowed
  end

  defp put(map, key, value), do: Map.put(map, key, value)

  describe "Role.new/1 with a valid map" do
    test "returns a Role with the values of the map" do
      role = role!(@dev_role)

      assert is_struct(role, Role)
      assert role.name == "dev-read"
      assert role.groups == [@dev]
      assert role.allow == ["telemetry/dev/#", "events/dev/#"]
      assert role.deny == ["events/dev/secrets/#"]
    end

    test "accepts empty levels, a bare +, a bare # and $-filters" do
      role = role!(put(@dev_role, "allow", ["a//b", "+", "#", "$SYS/#", "a/+/c/#", "日/€"]))
      assert role.allow == ["a//b", "+", "#", "$SYS/#", "a/+/c/#", "日/€"]
    end

    test "accepts empty allow and deny lists" do
      role = role!(%{@dev_role | "allow" => [], "deny" => []})
      assert role.allow == []
      assert role.deny == []
    end
  end

  describe "Role.new/1 rejects bad input" do
    for value <- [nil, "dev", 1, [], [{"name", "dev"}], {:ok, %{}}] do
      test "a value that is not a map: #{inspect(value)}" do
        assert {:error, _} = Role.new(unquote(Macro.escape(value)))
      end
    end

    test "atom keys" do
      atom_map = %{name: "dev-read", groups: [@dev], allow: ["a/#"], deny: []}
      assert {:error, _} = Role.new(atom_map)
    end

    test "a mix of string keys and one atom key" do
      assert {:error, _} = Role.new(Map.put(@dev_role, :extra, "x"))
    end

    test "an unknown string key" do
      assert {:error, _} = Role.new(put(@dev_role, "extra", "x"))
      assert {:error, _} = Role.new(put(@dev_role, "Allow", ["#"]))
    end

    test "an unknown key does not become an atom" do
      key = "unknown_key_#{System.unique_integer([:positive])}_ml1qx2"
      assert {:error, reason} = Role.new(put(@dev_role, key, "x"))
      assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
      refute inspect(reason) =~ ":#{key}"
    end

    test "a value does not become an atom" do
      name = "role_name_#{System.unique_integer([:positive])}_ml1qx2"
      assert {:error, _} = Role.new(%{@dev_role | "name" => name, "allow" => ["a+"]})
      assert {:ok, _} = Role.new(%{@dev_role | "name" => name})
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "a missing name" do
      assert {:error, _} = Role.new(Map.delete(@dev_role, "name"))
    end

    for value <- [nil, 1, :dev, ~c"dev", ["dev"], %{}] do
      test "a name that is not a string: #{inspect(value)}" do
        assert {:error, _} = Role.new(put(@dev_role, "name", unquote(Macro.escape(value))))
      end
    end

    for key <- ["groups", "allow", "deny"] do
      for value <- [nil, "a/#", :a, 1, %{"a" => "b"}, {"a/#"}] do
        test "#{key} that is not a list: #{inspect(value)}" do
          map = put(@dev_role, unquote(key), unquote(Macro.escape(value)))
          assert {:error, _} = Role.new(map)
        end
      end

      for value <- [nil, :a, 1, ~c"a/#", ["a/#"], {"a/#"}] do
        test "#{key} with an element that is not a string: #{inspect(value)}" do
          map = put(@dev_role, unquote(key), ["ok/#", unquote(Macro.escape(value))])
          assert {:error, _} = Role.new(map)
        end
      end

      test "#{key} as an improper list" do
        map = put(@dev_role, unquote(key), ["a/#" | "b/#"])
        assert {:error, _} = Role.new(map)
      end
    end

    for {label, filter} <- @invalid_filters do
      test "an invalid allow filter: #{label}" do
        map = put(@dev_role, "allow", ["ok/#", unquote(filter)])
        assert {:error, _} = Role.new(map)
      end

      # The deny filter is the fail-open risk: matches?/2 does not validate.
      test "an invalid deny filter: #{label}" do
        map = put(@dev_role, "deny", ["ok/#", unquote(filter)])
        assert {:error, _} = Role.new(map)
      end
    end
  end

  describe "compile/2" do
    test "returns a Scope" do
      assert is_struct(Authz.compile([role!(@dev_role)], [@dev]), Scope)
      assert is_struct(Authz.compile([], []), Scope)
    end

    test "a role applies when one of its groups equals a user group" do
      scope = scope([@dev_role, @ops_role], [@dev])

      assert scope.roles == ["dev-read"]
      assert Authz.visible?(scope, "telemetry/dev/t1")
      refute Authz.visible?(scope, "telemetry/prod/t1")
    end

    test "the group match is exact: no prefix, no case change, no extra slash" do
      for groups <- [
            ["/mqtt-lens/dev/sub"],
            ["/mqtt-lens"],
            ["/MQTT-LENS/dev"],
            ["/mqtt-lens/dev/"],
            ["mqtt-lens/dev"],
            [" /mqtt-lens/dev"]
          ] do
        scope = scope([@dev_role], groups)
        assert scope.roles == [], "groups #{inspect(groups)}"
        refute Authz.visible?(scope, "telemetry/dev/t1"), "groups #{inspect(groups)}"
      end
    end

    test "a role with many groups applies when any one matches" do
      role = put(@dev_role, "groups", ["/other", @dev])
      assert scope([role], [@dev]).roles == ["dev-read"]
    end

    test "no applied role gives a scope that sees nothing" do
      for scope <- [
            scope([], [@dev]),
            scope([@dev_role, @ops_role], []),
            scope([@ops_role], ["/x"])
          ] do
        assert scope.roles == []
        refute Authz.visible?(scope, "telemetry/dev/t1")
        refute Authz.visible?(scope, "a")
        refute Authz.visible?(scope, "$SYS/broker/uptime")
      end
    end

    test "the default Scope struct sees nothing" do
      scope = struct(Scope)
      assert scope.view == []
      refute Authz.visible?(scope, "a")
      refute Authz.visible?(scope, "telemetry/dev/t1")
    end

    test "a new scope has an empty view" do
      assert scope([@dev_role], [@dev]).view == []
    end

    test "the allow filters of all applied roles add up" do
      other = %{"name" => "other", "groups" => [@ops], "allow" => ["fleet/#"], "deny" => []}
      scope = scope([@dev_role, other], [@dev, @ops])

      assert Enum.sort(scope.roles) == ["dev-read", "other"]
      assert Authz.visible?(scope, "telemetry/dev/t1")
      assert Authz.visible?(scope, "fleet/truck/7")
      refute Authz.visible?(scope, "telemetry/prod/t1")
    end

    test "a deny of one applied role hides a topic that another role allows" do
      scope = scope([@dev_role, @ops_role], [@dev, @ops])

      assert Authz.visible?(scope, "events/dev/door")
      assert Authz.visible?(scope, "anything/else")
      refute Authz.visible?(scope, "events/dev/secrets/key")
      refute Authz.visible?(scope, "events/dev/secrets")
    end

    test "a deny of a role that does not apply has no effect" do
      scope = scope([@dev_role, @ops_role], [@ops])
      assert Authz.visible?(scope, "events/dev/secrets/key")
    end
  end

  describe "roles_for_groups/2" do
    test "returns the names of the roles that apply" do
      roles = Enum.map([@dev_role, @ops_role, @sys_role], &role!/1)

      assert Authz.roles_for_groups(roles, [@dev]) == ["dev-read"]
      assert Enum.sort(Authz.roles_for_groups(roles, [@ops])) == ["ops-read-all", "sys-read"]

      assert Enum.sort(Authz.roles_for_groups(roles, [@dev, @ops])) ==
               ["dev-read", "ops-read-all", "sys-read"]
    end

    test "returns [] when no role applies" do
      roles = Enum.map([@dev_role, @ops_role], &role!/1)

      assert Authz.roles_for_groups(roles, []) == []
      assert Authz.roles_for_groups(roles, ["/mqtt-lens/dev/sub", "/MQTT-LENS/ops"]) == []
      assert Authz.roles_for_groups([], [@dev]) == []
    end

    test "gives the same names as compile/2" do
      roles = Enum.map([@dev_role, @ops_role, @sys_role], &role!/1)

      for groups <- [[], [@dev], [@ops], [@dev, @ops], ["/x"]] do
        assert Enum.sort(Authz.roles_for_groups(roles, groups)) ==
                 Enum.sort(Authz.compile(roles, groups).roles)
      end
    end
  end

  describe "visible?/2" do
    test "true only when an allow matches and no deny matches" do
      scope = scope([@dev_role], [@dev])

      assert Authz.visible?(scope, "telemetry/dev/t1")
      assert Authz.visible?(scope, "telemetry/dev")
      assert Authz.visible?(scope, "events/dev/a/b/c")
      refute Authz.visible?(scope, "telemetry/devx/t1")
      refute Authz.visible?(scope, "Telemetry/dev/t1")
      refute Authz.visible?(scope, "events/dev/secrets/key")
      refute Authz.visible?(scope, "events/dev/secrets")
      assert Authz.visible?(scope, "events/dev/secretsx")
    end

    test "a $-topic does not match an allow with a first-level # or +" do
      scope =
        scope(
          [
            %{
              "name" => "w",
              "groups" => [@ops],
              "allow" => ["#", "+/#", "+/broker/+"],
              "deny" => []
            }
          ],
          [@ops]
        )

      assert Authz.visible?(scope, "a/broker/x")
      refute Authz.visible?(scope, "$SYS/broker/uptime")
      refute Authz.visible?(scope, "$SYS")
      refute Authz.visible?(scope, "$share/g/t")
    end

    test "a $-topic is visible with an allow whose first level is the same $-level" do
      scope = scope([@ops_role, @sys_role], [@ops])

      assert Authz.visible?(scope, "$SYS/broker/uptime")
      assert Authz.visible?(scope, "$SYS")
      refute Authz.visible?(scope, "$other/broker/uptime")
      refute Authz.visible?(scope, "$sys/broker/uptime")
    end

    for {label, topic} <- @invalid_topics do
      test "false for an invalid topic, also with allow #: #{label}" do
        scope = scope([@ops_role], [@ops])
        refute Authz.visible?(scope, unquote(topic))
      end
    end

    for value <- @non_binaries do
      test "false and no raise for a non-binary topic: #{inspect(value)}" do
        scope = scope([@ops_role], [@ops])
        assert Authz.visible?(scope, unquote(Macro.escape(value))) == false
      end
    end

    test "a valid topic of the maximum length is visible with allow #" do
      scope = scope([@ops_role], [@ops])
      assert Authz.visible?(scope, String.duplicate("a", 65_535))
    end

    test "every view filter must match" do
      scope = scope([@ops_role], [@ops]) |> narrow!("a/#") |> narrow!("+/b/#")

      assert Authz.visible?(scope, "a/b/c")
      assert Authz.visible?(scope, "a/b")
      refute Authz.visible?(scope, "a/c")
      refute Authz.visible?(scope, "x/b/c")
    end
  end

  describe "narrow/2" do
    test "appends a valid filter to the view and keeps the rest" do
      base = scope([@dev_role], [@dev])
      one = narrow!(base, "telemetry/#")
      two = narrow!(one, "+/dev/+")

      assert one.view == ["telemetry/#"]
      assert two.view == ["telemetry/#", "+/dev/+"]
      assert two.roles == base.roles
      assert two.allow == base.allow
      assert two.deny == base.deny
    end

    test "narrows what is visible" do
      scope = narrow!(scope([@dev_role], [@dev]), "telemetry/#")

      assert Authz.visible?(scope, "telemetry/dev/t1")
      refute Authz.visible?(scope, "events/dev/door")
    end

    test "a wide view filter does not widen the scope" do
      base = scope([@dev_role], [@dev])

      for filter <- ["#", "+/#", "$SYS/#", "events/dev/secrets/#", "+"] do
        scope = narrow!(base, filter)
        refute Authz.visible?(scope, "telemetry/prod/t1"), filter
        refute Authz.visible?(scope, "events/dev/secrets/key"), filter
        refute Authz.visible?(scope, "$SYS/broker/uptime"), filter
      end
    end

    test "two disjoint view filters show nothing" do
      scope = scope([@ops_role], [@ops]) |> narrow!("a/#") |> narrow!("b/#")

      refute Authz.visible?(scope, "a/x")
      refute Authz.visible?(scope, "b/x")
    end

    test "a narrow of a scope that sees nothing still sees nothing" do
      scope = narrow!(scope([], [@dev]), "#")
      refute Authz.visible?(scope, "a")
    end

    for {label, filter} <- @invalid_filters do
      test "rejects an invalid filter: #{label}" do
        scope = scope([@ops_role], [@ops])
        assert {:error, _} = Authz.narrow(scope, unquote(filter))
      end
    end

    for value <- @non_binaries do
      test "rejects a non-binary filter: #{inspect(value)}" do
        scope = scope([@ops_role], [@ops])
        assert {:error, _} = Authz.narrow(scope, unquote(Macro.escape(value)))
      end
    end
  end

  describe "inspect/1 of a Scope" do
    @secret_role %{
      "name" => "secret-role",
      "groups" => [@ops],
      "allow" => ["allowtoken/#", "+/allowplus"],
      "deny" => ["denytoken/#"]
    }

    test "shows the role names and no filters" do
      scope = narrow!(scope([@secret_role], [@ops]), "viewtoken/#")

      for text <- [inspect(scope), inspect({:ok, scope}), inspect(%{scope: [scope]})] do
        assert text =~ "secret-role"
        refute text =~ "allowtoken"
        refute text =~ "allowplus"
        refute text =~ "denytoken"
        refute text =~ "viewtoken"
        refute text =~ "allow:"
        refute text =~ "deny:"
        refute text =~ "view:"
      end
    end

    test "does not show the filters with pretty printing and no limit" do
      scope = narrow!(scope([@secret_role], [@ops]), "viewtoken/#")
      text = inspect(scope, pretty: true, limit: :infinity, printable_limit: :infinity)

      refute text =~ "allowtoken"
      refute text =~ "denytoken"
      refute text =~ "viewtoken"
    end
  end
end
