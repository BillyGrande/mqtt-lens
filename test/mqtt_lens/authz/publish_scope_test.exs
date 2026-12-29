defmodule MqttLens.Authz.PublishScopeTest do
  @moduledoc """
  The permission to send, `MqttLens.Authz.PublishScope` (ml-orl.2).

  Spec: features/publish.md, rules P1.3 to P1.6. Contract under test:

    * `PublishScope.compile(roles, user_groups)` always returns a `%PublishScope{}`.
      The roles that apply are the roles that apply for `Authz.compile/2`.
    * `PublishScope.permits?(publish_scope, topic)` is `true` only for a valid topic
      name when a `publish` filter of an applied role matches it and no `deny` filter
      of an applied role matches it. Each other input gives `false` and no raise.
    * The field `checked` has the sealed closure. Its default is `nil`. `permits?/2`
      uses only this closure, and only when `PublishScope` made it.
    * `inspect/1` shows no filter.

  The tests use `struct/2` and `is_struct/2`, not a `%PublishScope{}` literal, so that
  each test fails alone while the module is missing.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role
  alias MqttLens.Authz.Scope

  @g "/testers"
  @other "/others"

  # Topics for the "permits nothing" and "shows nothing" checks.
  @probes ["lab/test/a/set", "lab/test/b", "lab/test", "a", "a/b", "x/y/z", "$SYS/broker/uptime"]

  defp role!(fields) do
    map =
      Map.merge(
        %{"name" => "tester", "groups" => [@g], "allow" => [], "deny" => []},
        Map.new(fields, fn {key, value} -> {Atom.to_string(key), value} end)
      )

    assert {:ok, role} = Role.new(map)
    role
  end

  defp sender(fields \\ []), do: role!(Keyword.merge([publish: ["lab/test/+/set"]], fields))

  # A role that reads each topic and sends nothing.
  defp reader, do: role!(name: "reader", allow: ["#", "$SYS/#"])

  defp publish_scope(roles, groups \\ [@g]), do: PublishScope.compile(roles, groups)

  defp assert_permits_nothing(scope, label) do
    for topic <- @probes do
      assert PublishScope.permits?(scope, topic) == false, "#{label}: #{topic} is permitted"
    end
  end

  defp assert_shows_nothing(scope, label) do
    for topic <- @probes do
      assert Authz.visible?(scope, topic) == false, "#{label}: #{topic} is visible"
    end
  end

  # A send permission and a read scope that each match many of the probe topics.
  defp wide_publish, do: publish_scope([role!(publish: ["lab/test/+/set", "a", "a/+", "x/+/+"])])
  defp wide_read, do: Authz.compile([reader()], [@g])

  describe "P1.3: a publish filter must match" do
    test "the filter of the spec example" do
      scope = publish_scope([sender()])
      assert is_struct(scope, PublishScope)
      assert PublishScope.permits?(scope, "lab/test/a/set") == true
      assert PublishScope.permits?(scope, "lab/test//set") == true

      for topic <- [
            "lab/test/a",
            "lab/test/a/b/set",
            "lab/test/a/set/x",
            "lab/test/a/get",
            "LAB/test/a/set",
            "lab/test/a/set/",
            "/lab/test/a/set"
          ] do
        assert PublishScope.permits?(scope, topic) == false, topic
      end
    end

    test "the filters of all applied roles count, and only of these" do
      roles = [
        sender(name: "a", publish: ["lab/a"]),
        sender(name: "b", publish: ["lab/x", "lab/b"]),
        sender(name: "c", groups: [@other], publish: ["lab/c"])
      ]

      scope = publish_scope(roles)
      assert PublishScope.permits?(scope, "lab/a")
      assert PublishScope.permits?(scope, "lab/x")
      assert PublishScope.permits?(scope, "lab/b")
      refute PublishScope.permits?(scope, "lab/c")
    end

    test "the group match is exact and case-sensitive" do
      for groups <- [[], ["/TESTERS"], ["testers"], ["/testers/"], ["/testers/sub"]] do
        assert_permits_nothing(publish_scope([sender()], groups), inspect(groups))
      end
    end

    test "a value that is not a valid topic name is never permitted" do
      scope = publish_scope([sender(publish: ["lab/test/+/set", "lab/+"])])
      assert PublishScope.permits?(scope, "lab/a")

      for topic <- [
            "",
            "lab/test/+/set",
            "lab/+",
            "lab/#",
            "lab/a+",
            "lab/a#",
            <<"lab/a", 0>>,
            <<"lab/", 0xFF>>,
            "lab/" <> String.duplicate("a", 65_536),
            nil,
            1,
            :a,
            ~c"lab/a",
            ["lab", "a"],
            %{}
          ] do
        assert PublishScope.permits?(scope, topic) == false,
               inspect(topic, printable_limit: 40)
      end
    end
  end

  describe "P1.3, criterion 3: a deny filter of any applied role wins" do
    test "a deny of the same role" do
      scope = publish_scope([sender(deny: ["lab/test/secret/#"])])
      assert PublishScope.permits?(scope, "lab/test/a/set")
      refute PublishScope.permits?(scope, "lab/test/secret/set")
    end

    test "a deny of an applied role with no publish list, in each order of the roles" do
      denier = role!(name: "denier", deny: ["lab/test/secret/#"])

      for roles <- [[sender(), denier], [denier, sender()]] do
        scope = publish_scope(roles)
        assert PublishScope.permits?(scope, "lab/test/a/set")
        refute PublishScope.permits?(scope, "lab/test/secret/set")
      end
    end

    test "a deny of an applied role that has a different publish list" do
      other = sender(name: "other", publish: ["lab/other"], deny: ["lab/test/b/+"])
      scope = publish_scope([sender(), other])
      assert PublishScope.permits?(scope, "lab/other")
      assert PublishScope.permits?(scope, "lab/test/a/set")
      refute PublishScope.permits?(scope, "lab/test/b/set")
    end

    test "a deny of a role that applies through a second group of the user" do
      denier = role!(name: "denier", groups: [@other], deny: ["lab/#"])
      assert PublishScope.permits?(publish_scope([sender(), denier], [@g]), "lab/test/a/set")

      refute PublishScope.permits?(
               publish_scope([sender(), denier], [@g, @other]),
               "lab/test/a/set"
             )
    end

    test "each kind of matching deny filter wins over an exact publish filter" do
      for deny <- ["#", "+/#", "lab/#", "lab/a/#", "lab/+", "+/a", "lab/a"] do
        for roles <- [
              [sender(publish: ["lab/a"], deny: [deny])],
              [sender(publish: ["lab/a"]), role!(name: "denier", deny: ["zzz", deny])]
            ] do
          refute PublishScope.permits?(publish_scope(roles), "lab/a"), deny
        end
      end
    end

    test "allow does not cancel a deny" do
      roles = [sender(deny: ["lab/test/a/set"]), reader()]
      refute PublishScope.permits?(publish_scope(roles), "lab/test/a/set")
    end
  end

  describe "P1.4, criterion 2: read and send are separate" do
    test "allow gives no permission to send" do
      assert_permits_nothing(publish_scope([reader()]), "allow only")

      scope = publish_scope([sender(allow: ["#"]), reader()])
      assert PublishScope.permits?(scope, "lab/test/a/set")
      for topic <- @probes -- ["lab/test/a/set"], do: refute(PublishScope.permits?(scope, topic))
    end

    test "publish gives no read access" do
      roles = [sender(allow: ["lab/read/#"])]
      scope = Authz.compile(roles, [@g])
      assert Authz.visible?(scope, "lab/read/a")
      refute Authz.visible?(scope, "lab/test/a/set")
      # The user can send to a topic that the user cannot read.
      assert PublishScope.permits?(publish_scope(roles), "lab/test/a/set")
    end

    test "the read scope is the same with and without a publish list" do
      fields = [allow: ["lab/#"], deny: ["lab/secret/#"]]
      with_list = Authz.compile([sender([publish: ["publishtoken/a", "lab/a"]] ++ fields)], [@g])
      without = Authz.compile([role!(fields)], [@g])

      assert Map.delete(with_list, :checked) == Map.delete(without, :checked)

      for topic <- ["lab/a", "lab/secret/a", "publishtoken/a", "a"] do
        assert Authz.visible?(with_list, topic) == Authz.visible?(without, topic), topic
      end
    end

    test "the read scope holds no publish filter, also not in its closure" do
      scope = Authz.compile([sender(allow: ["allowtoken/#"], publish: ["publishtoken/a"])], [@g])
      {:env, env} = Function.info(scope.checked, :env)
      text = inspect({Map.from_struct(scope), env}, limit: :infinity)
      assert text =~ "allowtoken"
      refute text =~ "publishtoken"
    end
  end

  describe "P1.5, criterion 4: a value of one kind never works as the other" do
    test "the controls: each value works with its own function" do
      for topic <- ["lab/test/a/set", "a", "a/b", "x/y/z"] do
        assert PublishScope.permits?(wide_publish(), topic), topic
      end

      for topic <- @probes, do: assert(Authz.visible?(wide_read(), topic), topic)
    end

    test "a Scope with a publish closure shows nothing" do
      closure = wide_publish().checked
      assert is_function(closure)

      changed = %{wide_read() | checked: closure}
      assert_shows_nothing(changed, "compiled scope")

      hand_made = struct(Scope, roles: ["r"], allow: ["#"], checked: closure)
      assert_shows_nothing(hand_made, "struct/2")

      for scope <- [changed, hand_made], filter <- ["#", "a", "lab/#"] do
        assert {:ok, narrowed} = Authz.narrow(scope, filter)
        assert_shows_nothing(narrowed, "narrow #{filter}")
      end
    end

    test "a PublishScope with a read closure permits nothing" do
      read = wide_read()
      assert {:ok, narrowed} = Authz.narrow(read, "#")

      for %{checked: closure} <- [read, narrowed] do
        assert_permits_nothing(%{wide_publish() | checked: closure}, "compiled")
        assert_permits_nothing(struct(PublishScope, checked: closure), "struct/2")
      end
    end

    test "no function takes one value in place of the other" do
      assert_permits_nothing(wide_read(), "Scope")
      assert_shows_nothing(wide_publish(), "PublishScope")
      assert Authz.narrow(wide_publish(), "#") == {:error, :not_a_scope}
    end
  end

  describe "P1.5, criterion 4: a hand-made value permits nothing" do
    test "the default value" do
      assert struct(PublishScope).checked == nil
      assert_permits_nothing(struct(PublishScope), "default")
    end

    test "a value that is not a function in checked" do
      for value <- [nil, true, :ok, 1, "a", ["lab/test/+/set"], [["a"]], {["a"], []}, %{a: 1}] do
        assert_permits_nothing(struct(PublishScope, checked: value), inspect(value))
      end
    end

    test "a closure or a capture from other code" do
      yes = true

      for closure <- [
            fn -> yes end,
            fn _ -> yes end,
            fn _, _ -> yes end,
            &is_tuple/1,
            &Function.identity/1,
            &Authz.visible?/2
          ] do
        assert_permits_nothing(struct(PublishScope, checked: closure), inspect(closure))
        assert_permits_nothing(%{wide_publish() | checked: closure}, inspect(closure))
      end
    end

    test "a capture of a public function of PublishScope" do
      for {name, arity} <- PublishScope.__info__(:functions) do
        closure = Function.capture(PublishScope, name, arity)
        assert_permits_nothing(struct(PublishScope, checked: closure), "#{name}/#{arity}")
      end
    end

    test "a change of each other field permits no more topics" do
      base = publish_scope([sender(deny: ["lab/test/secret/#"])])
      keys = base |> Map.from_struct() |> Map.delete(:checked) |> Map.keys()
      topics = ["lab/test/secret/set" | @probes]

      for key <- keys,
          value <- [nil, [], ["#"], [["a"]], ["a", "a/+", "lab/test/secret/set"], "#", true],
          topic <- topics do
        changed = Map.put(base, key, value)

        assert PublishScope.permits?(changed, topic) == (topic == "lab/test/a/set"),
               "#{key} #{inspect(value)}: #{topic}"

        without_closure = %{changed | checked: nil}
        assert PublishScope.permits?(without_closure, topic) == false, "#{key}: #{topic}"
      end
    end

    test "a value that is not a PublishScope" do
      closure = wide_publish().checked

      for value <- [
            nil,
            true,
            "scope",
            [],
            %{},
            %{checked: closure},
            closure,
            %{__struct__: PublishScope},
            %{__struct__: Scope, checked: closure}
          ] do
        assert_permits_nothing(value, inspect(value, structs: false))
      end
    end
  end

  describe "P1.6: fail closed" do
    # struct!/2 raises when a field does not exist.
    defp raw_role(fields) do
      defaults = [name: "raw", groups: [@g], allow: [], deny: [], publish: ["lab/test/+/set"]]
      struct!(Role, Keyword.merge(defaults, fields))
    end

    test "the control: a valid role that Role.new/1 did not make" do
      assert PublishScope.permits?(publish_scope([raw_role([])]), "lab/test/a/set")
    end

    test "one invalid role in the list, applied or not, at each place" do
      too_many = for i <- 1..33, do: "lab/#{i}"

      for bad <- [
            [name: ""],
            [name: nil],
            [groups: [@g, 1]],
            [allow: ["a/#/b"]],
            [allow: nil],
            [deny: ["secret/#/x"]],
            [deny: ["a" | "b"]],
            [publish: ["lab/test/+/set", "lab/#"]],
            [publish: ["lab/test/+/set", "+/a"]],
            [publish: ["lab/test/+/set", "$SYS/a"]],
            [publish: ["lab/test/+/set", "a+"]],
            [publish: ["lab/test/+/set", :a]],
            [publish: ["lab/test/+/set" | "a"]],
            [publish: nil],
            [publish: "lab/test/+/set"],
            [publish: ["lab/test/+/set" | too_many]]
          ],
          groups <- [[@g], [@other]] do
        fields = if Keyword.has_key?(bad, :groups), do: bad, else: [{:groups, groups} | bad]
        invalid = raw_role(fields)
        label = inspect(fields, limit: 6)

        for roles <- [[invalid], [invalid, sender()], [sender(), invalid]] do
          assert_permits_nothing(publish_scope(roles), label)
        end
      end
    end

    test "a role with an invalid publish list also gives no read access and no role" do
      # features/authorization.md: if any role is invalid, no role applies.
      for publish <- [["lab/#"], ["+/a"], ["$SYS/a"], nil] do
        roles = [reader(), raw_role(groups: [@other], publish: publish)]
        assert_shows_nothing(Authz.compile(roles, [@g]), inspect(publish))
        assert Authz.roles_for_groups(roles, [@g]) == []
      end
    end

    test "a list of roles that is not valid gives a value that permits nothing" do
      bare = %{__struct__: Role}

      for roles <- [
            [],
            nil,
            "x",
            sender(),
            %{},
            [nil],
            [sender(), nil],
            [sender(), %{}],
            [sender(), bare],
            [sender() | sender()],
            [sender(), Map.from_struct(sender())]
          ] do
        scope = publish_scope(roles)
        label = inspect(roles, structs: false)
        assert is_struct(scope, PublishScope), label
        assert_permits_nothing(scope, label)
      end
    end

    test "user groups that are not a list of strings give a value that permits nothing" do
      for groups <- [nil, @g, :all, %{}, [@g, 1], [:a, @g], [@g | @g], {@g}] do
        scope = publish_scope([sender()], groups)
        assert is_struct(scope, PublishScope), inspect(groups)
        assert_permits_nothing(scope, inspect(groups))
      end
    end
  end

  test "inspect/1 shows no filter" do
    scope = publish_scope([sender(publish: ["publishtoken/a"], deny: ["denytoken/#"])])
    assert PublishScope.permits?(scope, "publishtoken/a")

    text = inspect(scope, limit: :infinity, printable_limit: :infinity)
    refute text =~ "publishtoken"
    refute text =~ "denytoken"
  end
end
