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

  ml-1qx.2.1: a Role or a Scope made with `struct/2` skips `Role.new/1` and
  `narrow/2`. `compile/2` and `visible?/2` must not trust their content. A role
  list with one invalid role compiles to a Scope that sees nothing (the spec
  says that an invalid filter fails closed). `visible?/2` on a Scope with an
  invalid allow, deny or view value is false for every topic.

  ml-1qx.2.1.1: `roles_for_groups/2` (the login gate) uses the same checked
  roles as `compile/2`. One invalid role in the list gives [] and no raise.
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

  # Topics for the "sees nothing" checks of ml-1qx.2.1. Each one is visible
  # with allow # and $SYS/# when nothing else stops it.
  @probe_topics [
    "secret/a/x",
    "a",
    "telemetry/dev/t1",
    "events/dev/secrets/key",
    "fleet/truck/7",
    "$SYS/broker/uptime"
  ]

  # A Role made with struct/2, so Role.new/1 does not check it. Without the
  # fields, it applies to @ops and allows everything.
  defp raw_role(fields) do
    defaults = %{name: "raw", groups: [@ops], allow: ["#", "$SYS/#"], deny: []}
    struct(Role, Map.merge(defaults, Map.new(fields)))
  end

  # A Scope made with struct/2. Without the fields, it sees every topic.
  defp raw_scope(fields) do
    defaults = %{roles: ["raw"], allow: ["#", "$SYS/#"], deny: [], view: []}
    struct(Scope, Map.merge(defaults, Map.new(fields)))
  end

  defp assert_sees_nothing(scope, label) do
    assert is_struct(scope, Scope), "#{label}: not a Scope: #{inspect(scope, structs: false)}"

    for topic <- @probe_topics do
      assert Authz.visible?(scope, topic) == false, "#{label}: #{inspect(topic)} is visible"
    end
  end

  describe "compile/2 with a Role that Role.new/1 did not check (ml-1qx.2.1)" do
    # Spec features/authorization.md: an invalid filter stops the application
    # (fail closed). compile/2 returns a Scope, so the fail-closed result is a
    # Scope that sees nothing. One invalid role in the list is sufficient,
    # also when the role does not apply to the user groups.

    test "the control: a valid raw role with allow # sees the probe topics" do
      scope = Authz.compile([raw_role([])], [@ops])
      for topic <- @probe_topics, do: assert(Authz.visible?(scope, topic), topic)
    end

    test "the probe: allow #, deny secret/#/x does not show secret/a/x" do
      scope = Authz.compile([raw_role(deny: ["secret/#/x"])], [@ops])

      refute Authz.visible?(scope, "secret/a/x")
      assert_sees_nothing(scope, "deny secret/#/x")
    end

    for {label, filter} <- @invalid_filters do
      test "an invalid deny filter gives a scope that sees nothing: #{label}" do
        role = raw_role(deny: [unquote(filter)])
        assert_sees_nothing(Authz.compile([role], [@ops]), unquote(label))
      end

      test "an invalid deny filter after valid ones gives a scope that sees nothing: #{label}" do
        role = raw_role(deny: ["events/dev/secrets/#", unquote(filter)])
        assert_sees_nothing(Authz.compile([role], [@ops]), unquote(label))
      end

      test "an invalid allow filter gives a scope that sees nothing: #{label}" do
        role = raw_role(allow: ["#", "$SYS/#", unquote(filter)])
        assert_sees_nothing(Authz.compile([role], [@ops]), unquote(label))
      end
    end

    for value <- @non_binaries do
      test "a non-binary deny element gives a scope that sees nothing: #{inspect(value)}" do
        role = raw_role(deny: [unquote(Macro.escape(value))])
        assert_sees_nothing(Authz.compile([role], [@ops]), "deny element")
      end

      test "a non-binary allow element gives a scope that sees nothing: #{inspect(value)}" do
        role = raw_role(allow: ["#", "$SYS/#", unquote(Macro.escape(value))])
        assert_sees_nothing(Authz.compile([role], [@ops]), "allow element")
      end
    end

    for key <- [:allow, :deny, :groups], value <- [nil, "#", :all, %{"a" => "#"}, {"#"}] do
      test "#{key} that is not a list gives a scope that sees nothing: #{inspect(value)}" do
        role = raw_role([{unquote(key), unquote(Macro.escape(value))}])
        assert_sees_nothing(Authz.compile([role], [@ops]), "#{unquote(key)}")
      end
    end

    test "allow, deny and groups as improper lists give a scope that sees nothing" do
      for {key, value} <- [
            allow: ["#" | "$SYS/#"],
            deny: ["a" | "secret/#/x"],
            groups: [@ops | "/x"]
          ] do
        assert_sees_nothing(Authz.compile([raw_role([{key, value}])], [@ops]), "#{key}")
      end
    end

    for value <- [nil, :ops, ~c"/mqtt-lens/ops", 1] do
      test "a non-string group gives a scope that sees nothing: #{inspect(value)}" do
        role = raw_role(groups: [@ops, unquote(Macro.escape(value))])
        assert_sees_nothing(Authz.compile([role], [@ops]), "groups")
      end
    end

    for value <- [nil, :raw, 1, ~c"raw", ["raw"]] do
      test "a name that is not a string gives a scope that sees nothing: #{inspect(value)}" do
        role = raw_role(name: unquote(Macro.escape(value)))
        assert_sees_nothing(Authz.compile([role], [@ops]), "name")
      end
    end

    test "a valid applied role does not hide an invalid deny of another applied role" do
      roles = [role!(@ops_role), raw_role(groups: [@dev], deny: ["secret/#/x"])]
      assert_sees_nothing(Authz.compile(roles, [@ops, @dev]), "two roles")
      assert_sees_nothing(Authz.compile(Enum.reverse(roles), [@ops, @dev]), "two roles reversed")
    end

    test "an invalid role that does not apply still gives a scope that sees nothing" do
      roles = [role!(@ops_role), raw_role(groups: ["/other"], deny: ["secret/#/x"])]
      assert_sees_nothing(Authz.compile(roles, [@ops]), "role not applied")
    end

    test "an invalid allow of a role that does not apply gives a scope that sees nothing" do
      roles = [role!(@ops_role), raw_role(groups: ["/other"], allow: ["a/#/b"])]
      assert_sees_nothing(Authz.compile(roles, [@ops]), "allow of role not applied")
    end

    test "a narrow of the result still sees nothing" do
      scope = Authz.compile([raw_role(deny: ["secret/#/x"])], [@ops])
      assert_sees_nothing(narrow!(scope, "#"), "after narrow #")
      assert_sees_nothing(narrow!(scope, "secret/#"), "after narrow secret/#")
    end
  end

  # ml-1qx.2.1.1: roles_for_groups/2 is the login gate (oidc-login.md: no
  # role -> 403 page, no session). It must use the same checked roles as
  # compile/2. One invalid role in the list gives [] (fail closed), also when
  # the invalid role does not apply. It never raises and never returns a
  # name that is not a binary.
  defp assert_no_roles(roles, groups, label) do
    result =
      try do
        Authz.roles_for_groups(roles, groups)
      rescue
        error -> flunk("#{label}: roles_for_groups/2 raised #{inspect(error)}")
      end

    assert result == [], "#{label}: roles_for_groups/2 gave #{inspect(result)}"
    assert Authz.compile(roles, groups).roles == [], "#{label}: compile/2 applied roles"
  end

  describe "roles_for_groups/2 with a Role that Role.new/1 did not check (ml-1qx.2.1.1)" do
    test "the control: a valid raw role gives its name, the same as compile/2" do
      roles = [role!(@ops_role), raw_role([])]

      assert Enum.sort(Authz.roles_for_groups(roles, [@ops])) == ["ops-read-all", "raw"]
      assert Enum.sort(Authz.compile(roles, [@ops]).roles) == ["ops-read-all", "raw"]
    end

    test "the probe: a good role and an applied role with deny a/#/b give []" do
      roles = [role!(@ops_role), raw_role(name: "x", deny: ["a/#/b"])]
      assert_no_roles(roles, [@ops], "probe")
      assert_no_roles(Enum.reverse(roles), [@ops], "probe reversed")
    end

    for {label, filter} <- @invalid_filters do
      test "an invalid deny filter of an applied role gives []: #{label}" do
        roles = [role!(@ops_role), raw_role(deny: [unquote(filter)])]
        assert_no_roles(roles, [@ops], unquote(label))
      end

      test "an invalid deny filter of a role that does not apply gives []: #{label}" do
        roles = [role!(@ops_role), raw_role(groups: ["/other"], deny: [unquote(filter)])]
        assert_no_roles(roles, [@ops], unquote(label))
      end

      test "an invalid allow filter gives []: #{label}" do
        roles = [role!(@ops_role), raw_role(allow: ["#", unquote(filter)])]
        assert_no_roles(roles, [@ops], unquote(label))
      end
    end

    for value <- @non_binaries do
      test "a non-binary deny element gives []: #{inspect(value)}" do
        roles = [role!(@ops_role), raw_role(deny: [unquote(Macro.escape(value))])]
        assert_no_roles(roles, [@ops], "deny element")
      end
    end

    for value <- [nil, :admin, :raw, 1, ~c"raw", ["raw"], {"raw"}, %{"name" => "raw"}] do
      test "a name that is not a string gives [] and no name: #{inspect(value)}" do
        roles = [role!(@ops_role), raw_role(name: unquote(Macro.escape(value)))]
        assert_no_roles(roles, [@ops], "name")
        assert_no_roles([raw_role(name: unquote(Macro.escape(value)))], [@ops], "name alone")
      end
    end

    test "improper groups give [] and do not raise" do
      for groups <- [["a" | "b"], [@ops | "/x"], ["/x" | @ops]] do
        assert_no_roles([raw_role(groups: groups)], ["a", @ops], inspect(groups))
        assert_no_roles([role!(@ops_role), raw_role(groups: groups)], [@ops], inspect(groups))
      end
    end

    for value <- [nil, :ops, ~c"/mqtt-lens/ops", 1] do
      test "a non-string group gives []: #{inspect(value)}" do
        roles = [role!(@ops_role), raw_role(groups: [@ops, unquote(Macro.escape(value))])]
        assert_no_roles(roles, [@ops], "groups")
      end
    end

    for key <- [:allow, :deny, :groups], value <- [nil, "#", :all, %{"a" => "#"}, {"#"}] do
      test "#{key} that is not a list gives [] and does not raise: #{inspect(value)}" do
        roles = [role!(@ops_role), raw_role([{unquote(key), unquote(Macro.escape(value))}])]
        assert_no_roles(roles, [@ops], "#{unquote(key)}")
      end
    end

    test "allow and deny as improper lists give []" do
      for {key, value} <- [allow: ["#" | "$SYS/#"], deny: ["a" | "secret/#/x"]] do
        assert_no_roles([role!(@ops_role), raw_role([{key, value}])], [@ops], "#{key}")
      end
    end

    test "an element that is not a Role gives [] and does not raise" do
      plain = %{name: "plain", groups: [@ops], allow: ["#"], deny: []}

      for bad <- [plain, @ops_role, nil, "raw", :raw, struct(Scope, roles: ["x"])] do
        assert_no_roles([role!(@ops_role), bad], [@ops], inspect(bad))
      end
    end

    test "a role list that is not a proper list gives [] and does not raise" do
      good = role!(@ops_role)

      for roles <- [[good | good], [good, good | :tail], nil, good, %{}] do
        assert_no_roles(roles, [@ops], inspect(roles, structs: false))
      end
    end

    test "agrees with compile/2 on valid and invalid role lists" do
      good = Enum.map([@dev_role, @ops_role, @sys_role], &role!/1)

      lists = [
        good,
        good ++ [raw_role([])],
        good ++ [raw_role(deny: ["secret/#/x"])],
        [raw_role(name: :admin) | good],
        [raw_role(groups: ["a" | "b"]) | good]
      ]

      for roles <- lists, groups <- [[], [@dev], [@ops], [@dev, @ops], ["/x"], ["a"]] do
        assert Enum.sort(Authz.roles_for_groups(roles, groups)) ==
                 Enum.sort(Authz.compile(roles, groups).roles),
               "roles #{inspect(roles, structs: false)} groups #{inspect(groups)}"
      end
    end
  end

  describe "visible?/2 with a Scope that compile/2 did not make (ml-1qx.2.1)" do
    test "the control: a valid raw scope with allow # sees the probe topics" do
      scope = raw_scope([])
      for topic <- @probe_topics, do: assert(Authz.visible?(scope, topic), topic)
    end

    test "the probe: allow #, deny secret/#/x does not show any topic" do
      assert_sees_nothing(raw_scope(deny: ["secret/#/x"]), "deny secret/#/x")
    end

    for {label, filter} <- @invalid_filters do
      test "an invalid deny filter: false for every topic: #{label}" do
        assert_sees_nothing(raw_scope(deny: [unquote(filter)]), unquote(label))
      end

      test "an invalid allow filter: false for every topic: #{label}" do
        assert_sees_nothing(raw_scope(allow: ["#", "$SYS/#", unquote(filter)]), unquote(label))
      end

      test "an invalid view filter: false for every topic: #{label}" do
        assert_sees_nothing(raw_scope(view: ["#", unquote(filter)]), unquote(label))
        assert_sees_nothing(raw_scope(view: [unquote(filter), "#"]), unquote(label))
      end
    end

    for value <- @non_binaries do
      test "a non-binary element: false and no raise: #{inspect(value)}" do
        v = unquote(Macro.escape(value))
        assert_sees_nothing(raw_scope(allow: ["#", "$SYS/#", v]), "allow element")
        assert_sees_nothing(raw_scope(deny: [v]), "deny element")
        assert_sees_nothing(raw_scope(view: ["#", v]), "view element")
      end
    end

    for key <- [:allow, :deny, :view], value <- [nil, "#", :all, %{"a" => "#"}, {"#"}] do
      test "#{key} that is not a list: false and no raise: #{inspect(value)}" do
        scope = raw_scope([{unquote(key), unquote(Macro.escape(value))}])
        assert_sees_nothing(scope, "#{unquote(key)}")
      end
    end

    test "allow, deny and view as improper lists: false and no raise" do
      for {key, value} <- [allow: ["#" | "$SYS/#"], deny: ["a" | "secret/#/x"], view: ["#" | "a"]] do
        assert_sees_nothing(raw_scope([{key, value}]), "#{key}")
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
