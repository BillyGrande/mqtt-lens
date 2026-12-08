defmodule MqttLens.AuthzShapesTest do
  @moduledoc """
  Input-shape tests (ml-1qx.2.1.3): `compile/2`, `roles_for_groups/2`,
  `Role.check/1`, `visible?/2` and `narrow/2` never raise on the probe inputs.
  All results fail closed.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Authz.Scope

  defp good do
    {:ok, role} =
      Role.new(%{"name" => "r", "groups" => ["grp"], "allow" => ["#"], "deny" => []})

    role
  end

  defp assert_empty_scope(scope) do
    assert %Scope{} = scope
    refute Authz.visible?(scope, "a")
    refute Authz.visible?(scope, "a/b")
    assert scope.roles == []
    assert scope.allow == []
  end

  describe "criterion 1: bad user_groups" do
    for {label, groups} <- [
          string: "grp",
          nil: nil,
          improper: ["x" | "grp"],
          non_binary_member: ["grp", 1],
          atom_member: [:grp],
          map: %{}
        ] do
      test "compile/2 with #{label} gives an empty scope" do
        assert_empty_scope(Authz.compile([good()], unquote(Macro.escape(groups))))
      end

      test "roles_for_groups/2 with #{label} gives [] and does not raise" do
        assert Authz.roles_for_groups([good()], unquote(Macro.escape(groups))) == []
      end
    end

    test "a proper list of binaries still works" do
      scope = Authz.compile([good()], ["grp"])
      assert Authz.visible?(scope, "a")
      assert Authz.roles_for_groups([good()], ["grp"]) == ["r"]
    end
  end

  describe "criterion 2: Role.check/1 and bare role maps" do
    test "check/1 returns :not_a_role for a bare struct map" do
      assert Role.check(%{__struct__: Role}) == {:error, :not_a_role}
    end

    test "check/1 returns :not_a_role when one field is missing" do
      for key <- [:name, :groups, :allow, :deny] do
        assert Role.check(Map.delete(good(), key)) == {:error, :not_a_role}
      end
    end

    test "compile/2 with a bare role map does not raise and sees nothing" do
      assert_empty_scope(Authz.compile([%{__struct__: Role}], ["grp"]))
      assert_empty_scope(Authz.compile([good(), %{__struct__: Role}], ["grp"]))
    end

    test "roles_for_groups/2 with a bare role map gives []" do
      assert Authz.roles_for_groups([%{__struct__: Role}], ["grp"]) == []
      assert Authz.roles_for_groups([good(), %{__struct__: Role}], ["grp"]) == []
    end
  end

  describe "criterion 3: visible?/2 with a non-Scope" do
    test "returns false" do
      refute Authz.visible?(nil, "a")
      refute Authz.visible?(%{__struct__: Scope, allow: ["#"]}, "a")
      refute Authz.visible?(%{}, "a")
      refute Authz.visible?("scope", "a")
    end
  end

  describe "criterion 4: narrow/2 with bad shapes" do
    test "improper view gives an error tuple" do
      scope = %Scope{allow: ["#"], view: ["a" | "b"]}
      assert {:error, _} = Authz.narrow(scope, "a")
    end

    test "improper view in a compiled scope gives an error tuple" do
      scope = %Scope{Authz.compile([good()], ["grp"]) | view: ["a" | "b"]}
      assert {:error, _} = Authz.narrow(scope, "a")
    end

    test "non-Scope gives an error tuple" do
      assert {:error, _} = Authz.narrow(%{}, "a")
      assert {:error, _} = Authz.narrow(nil, "a")
      assert {:error, _} = Authz.narrow(%{__struct__: Scope, allow: ["#"]}, "a")
    end

    test "a valid narrow still works" do
      scope = Authz.compile([good()], ["grp"])
      assert {:ok, narrowed} = Authz.narrow(scope, "a/#")
      assert Authz.visible?(narrowed, "a/b")
      refute Authz.visible?(narrowed, "c")
    end
  end

  describe "criterion 5: no raise on any probe" do
    test "all probes return" do
      bare = %{__struct__: Role}

      probes = [
        fn -> Authz.compile([good()], "grp") end,
        fn -> Authz.compile([good()], nil) end,
        fn -> Authz.compile([good()], ["x" | "grp"]) end,
        fn -> Authz.compile([bare], ["grp"]) end,
        fn -> Authz.roles_for_groups([good()], nil) end,
        fn -> Authz.roles_for_groups([good()], ["x" | "grp"]) end,
        fn -> Authz.roles_for_groups([bare], ["grp"]) end,
        fn -> Role.check(bare) end,
        fn -> Authz.visible?(%{__struct__: Scope, allow: ["#"]}, "a") end,
        fn -> Authz.visible?(nil, "a") end,
        fn -> Authz.narrow(%Scope{allow: ["#"], view: ["a" | "b"]}, "a") end,
        fn -> Authz.narrow(%{}, "a") end
      ]

      for probe <- probes, do: probe.()
    end
  end
end
