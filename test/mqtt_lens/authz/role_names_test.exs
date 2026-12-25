defmodule MqttLens.Authz.RoleNamesTest do
  @moduledoc """
  Names and groups of a role, and `inspect/1` of a role (ml-wwz, from
  ml-1qx.2.4, ml-1qx.3.3 and ml-1qx.2.2).

  Contract under test:

    * `Role.new/1` and `Role.check/1` refuse a name or a group that is blank,
      that is not valid UTF-8, that has a control, bidi or invisible character,
      or that is longer than 256 bytes. They never raise.
    * The reason is a closed value: `:bad_name` or `{:bad_name, atom}` for the
      name, `:bad_groups` (or `:bad_group`) or `{:bad_groups, atom}` for a
      group. It never has a part of the input.
    * `inspect/1` shows the name and the groups. It does not show `allow` and
      `deny`.

  The bad characters are in this file as numbers only. The set is the escape
  set of `MqttLens.Display`, written again here, so that the test does not use
  the code that it checks.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MqttLens.Authz
  alias MqttLens.Authz.Role

  @runs 500
  @max_bytes 256

  # Unicode category Cc.
  @control Enum.concat(0x00..0x1F, 0x7F..0x9F)
  @invisible Enum.concat([0x200B..0x200F, 0x202A..0x202E, 0x2066..0x2069, [0xFEFF]])

  @blank [
    {"empty", ""},
    {"one space", " "},
    {"more spaces", "    "},
    {"tab and line feed", "\t\n"},
    {"no-break space", <<0xA0::utf8>>},
    {"em space", <<0x2003::utf8>>},
    {"ideographic space", <<0x3000::utf8>>},
    {"mixed white space", <<" ", 0xA0::utf8, 0x3000::utf8, " ">>}
  ]

  @not_utf8 [
    {"the byte 0xFF", <<0xFF>>},
    {"0xFF after text", <<"dev", 0xFF>>},
    {"0xFF before text", <<0xFF, "dev">>},
    {"0xFF between text", <<"de", 0xFF, "v">>},
    {"an incomplete sequence", <<"dev", 0xE2, 0x82>>},
    {"a lone continuation byte", <<"dev", 0x80>>},
    {"an overlong slash", <<"dev", 0xC0, 0xAF>>},
    {"a surrogate", <<"dev", 0xED, 0xA0, 0x80>>},
    {"0xFF after spaces", <<"  ", 0xFF>>}
  ]

  @usual [
    "dev-read",
    "ops_read_all",
    "team:ops",
    "v1.2",
    "Dev Read All",
    "/mqtt-lens/dev",
    "/mqtt lens/dev team",
    "00000000-0000-0000-0000-000000000001",
    "cn=dev,ou=groups,dc=example,dc=org",
    "https://id.example.org/groups/dev",
    "équipe-développement",
    "Ομάδα λειτουργίας",
    "開発",
    "x"
  ]

  defp role_map(fields \\ %{}) do
    Map.merge(
      %{
        "name" => "dev",
        "groups" => ["/dev"],
        "allow" => ["allowtoken/#"],
        "deny" => ["denytoken/#"]
      },
      fields
    )
  end

  # A role that new/1 did not check.
  defp raw_role(map) do
    %Role{name: map["name"], groups: map["groups"], allow: map["allow"], deny: map["deny"]}
  end

  defp assert_refused(map, tags, label) do
    result = Role.new(map)
    assert match?({:error, _}, result), "#{label}: Role.new/1 accepts the role"
    {:error, reason} = result
    assert Role.check(raw_role(map)) == result, "#{label}: check/1 and new/1 do not agree"

    tag =
      case reason do
        {tag, detail} when is_atom(detail) -> tag
        tag -> tag
      end

    assert tag in tags, "#{label}: the reason is #{inspect(reason)}"
  end

  defp assert_name_refused(name, label),
    do: assert_refused(role_map(%{"name" => name}), [:bad_name], label)

  # The bad group can be at each place of the list.
  defp assert_group_refused(group, label) do
    for groups <- [[group], [group, "/a"], ["/a", group], ["/a", group, "/b"]] do
      assert_refused(role_map(%{"groups" => groups}), [:bad_groups, :bad_group], label)
    end
  end

  defp assert_accepted(map, label) do
    result = Role.new(map)
    assert match?({:ok, _}, result), "#{label}: Role.new/1 gives #{inspect(result)}"
    {:ok, role} = result
    assert role == raw_role(map), "#{label}: the role is changed"
    assert Role.check(role) == {:ok, role}, label
  end

  defp u(codepoint), do: "U+" <> Integer.to_string(codepoint, 16)

  describe "criterion 1: a blank name or group" do
    for {label, value} <- @blank do
      test "the name is refused: #{label}" do
        assert_name_refused(unquote(value), unquote(label))
      end

      test "the group is refused: #{label}" do
        assert_group_refused(unquote(value), unquote(label))
      end
    end
  end

  describe "criterion 1: a name or a group that is not valid UTF-8" do
    for {label, value} <- @not_utf8 do
      test "the name is refused: #{label}" do
        assert_name_refused(unquote(value), unquote(label))
      end

      test "the group is refused: #{label}" do
        assert_group_refused(unquote(value), unquote(label))
      end
    end
  end

  describe "criterion 1: control, bidi and invisible characters" do
    for {label, set} <- [{"control", @control}, {"bidi or invisible", @invisible}] do
      test "a name with a #{label} character is refused at each place" do
        for cp <- unquote(set),
            name <- [
              <<cp::utf8>>,
              <<cp::utf8, "dev">>,
              <<"d", cp::utf8, "v">>,
              <<"dev", cp::utf8>>
            ] do
          assert_name_refused(name, "#{u(cp)} in #{inspect(name)}")
        end
      end

      test "a group with a #{label} character is refused at each place" do
        for cp <- unquote(set),
            group <- [
              <<cp::utf8>>,
              <<cp::utf8, "/g">>,
              <<"/", cp::utf8, "g">>,
              <<"/g", cp::utf8>>
            ] do
          assert_group_refused(group, "#{u(cp)} in #{inspect(group)}")
        end
      end
    end

    test "a bad character after a letter that is not ASCII is refused" do
      assert_name_refused(<<"é", 0x202E::utf8, "é">>, "after a 2-byte letter")
      assert_group_refused(<<"/開", 0x00, "発">>, "after a 3-byte letter")
    end
  end

  describe "criterion 1: the maximum length is 256 bytes" do
    test "a name of 256 bytes is accepted and 257 bytes is refused" do
      assert_accepted(role_map(%{"name" => String.duplicate("n", @max_bytes)}), "256 bytes")
      assert_name_refused(String.duplicate("n", @max_bytes + 1), "257 bytes")
      assert_name_refused(String.duplicate("n", 100_000), "100000 bytes")
    end

    test "a group of 256 bytes is accepted and 257 bytes is refused" do
      assert_accepted(role_map(%{"groups" => [String.duplicate("g", @max_bytes)]}), "256 bytes")
      assert_group_refused(String.duplicate("g", @max_bytes + 1), "257 bytes")
      assert_group_refused(String.duplicate("g", 100_000), "100000 bytes")
    end

    test "the limit counts bytes, not characters" do
      fits = String.duplicate("é", 128)
      too_long = String.duplicate("é", 129)
      assert {byte_size(fits), byte_size(too_long)} == {256, 258}

      assert_accepted(role_map(%{"name" => fits, "groups" => [fits]}), "128 letters")
      assert_name_refused(too_long, "129 letters")
      assert_group_refused(too_long, "129 letters")
    end

    test "the limit is for each group, not for the list" do
      groups = for n <- 1..50, do: "/group-#{n}-" <> String.duplicate("g", 200)
      assert_accepted(role_map(%{"groups" => groups}), "50 groups")
    end
  end

  describe "criterion 1: no raise and a closed reason" do
    test "odd shapes with bad strings give an error" do
      for groups <- [
            [<<0xFF>> | "x"],
            ["" | ""],
            ["/a", "" | <<0xFF>>],
            ["", nil],
            [<<0xFF>>, 1],
            [<<1::3>>],
            <<0xFF>>
          ] do
        assert_refused(role_map(%{"groups" => groups}), [:bad_groups, :bad_group], "odd groups")
      end

      assert_name_refused(<<1::3>>, "a bitstring")
    end

    test "a role with a bad name and a bad group is refused" do
      map = role_map(%{"name" => "", "groups" => [<<0xFF>>]})
      assert_refused(map, [:bad_name, :bad_groups, :bad_group], "both")
    end

    property "any binary: no raise, and an accepted name or group is clean" do
      check all(value <- one_of([binary(), string(:utf8)]), max_runs: @runs) do
        for map <- [role_map(%{"name" => value}), role_map(%{"groups" => [value]})] do
          result = Role.new(map)
          assert Role.check(raw_role(map)) == result

          case result do
            {:ok, _role} -> assert clean?(value), "accepted: #{inspect(value)}"
            {:error, _reason} -> :ok
          end
        end
      end
    end

    property "a value from usual and bad parts is accepted only when no part is bad" do
      check all(value <- mixed_value(), max_runs: @runs) do
        expected = if clean?(value), do: :ok, else: :error

        assert elem(Role.new(role_map(%{"name" => value})), 0) == expected, inspect(value)
        assert elem(Role.new(role_map(%{"groups" => ["/a", value]})), 0) == expected
      end
    end
  end

  # Many usual parts and few bad parts, so that the two results occur often.
  defp mixed_value do
    bad = Enum.map(@control ++ @invisible, &<<&1::utf8>>) ++ [<<0xFF>>, <<0xC3>>]

    [
      {12, member_of(["a", "Z", "7", " ", "/", "-", "_", ":", ".", "é", "開"])},
      {1, member_of(bad)}
    ]
    |> frequency()
    |> list_of(max_length: 12)
    |> map(&IO.iodata_to_binary/1)
  end

  defp clean?(value) do
    String.valid?(value) and String.trim(value) != "" and byte_size(value) <= @max_bytes and
      Enum.all?(String.to_charlist(value), &(&1 not in @control and &1 not in @invisible))
  end

  describe "criterion 1: a role that new/1 did not check gives no access" do
    test "an empty group does not apply to a user with an empty group" do
      role = raw_role(role_map(%{"groups" => [""], "allow" => ["#"], "deny" => []}))

      assert Authz.roles_for_groups([role], [""]) == []
      refute Authz.visible?(Authz.compile([role], [""]), "a/b")
    end

    test "one role with a bad name closes the full list" do
      good = raw_role(role_map(%{"allow" => ["#"], "deny" => []}))
      assert Authz.roles_for_groups([good], ["/dev"]) == ["dev"]

      bad = %{good | name: <<"dev", 0x200B::utf8>>}
      assert Authz.roles_for_groups([good, bad], ["/dev"]) == []
      refute Authz.visible?(Authz.compile([good, bad], ["/dev"]), "a/b")
    end
  end

  describe "criterion 3: usual names and groups" do
    for value <- @usual do
      test "are accepted and not changed: #{value}" do
        assert_accepted(role_map(%{"name" => unquote(value)}), "name")
        assert_accepted(role_map(%{"groups" => [unquote(value)]}), "group")
      end
    end

    test "all usual groups in one role are accepted in order" do
      assert_accepted(role_map(%{"groups" => @usual}), "all groups")
    end
  end

  describe "criterion 6: inspect/1 of a Role" do
    defp assert_no_filters(text) do
      refute text =~ "allowtoken"
      refute text =~ "denytoken"
      refute text =~ "allow:"
      refute text =~ "deny:"
    end

    test "shows the name and the groups and no filters" do
      {:ok, role} = Role.new(role_map(%{"groups" => ["/dev", "/ops"]}))

      for text <- [
            inspect(role),
            inspect({:ok, role}),
            inspect(%{roles: [role]}),
            "#{inspect([role])}"
          ] do
        assert text =~ ~s(name: "dev")
        assert text =~ ~s(groups: ["/dev", "/ops"])
        assert_no_filters(text)
      end
    end

    test "does not show the filters with pretty printing and no limit" do
      {:ok, role} = Role.new(role_map())
      text = inspect(role, pretty: true, limit: :infinity, printable_limit: :infinity)

      assert text =~ ~s("dev")
      assert_no_filters(text)
    end

    test "does not show the filters of a role that new/1 did not check" do
      role = raw_role(role_map(%{"name" => nil, "deny" => ["denytoken/#/x"]}))
      assert_no_filters(inspect(role))
    end
  end
end
