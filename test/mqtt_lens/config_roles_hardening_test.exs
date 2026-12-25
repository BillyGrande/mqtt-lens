defmodule MqttLens.ConfigRolesHardeningTest do
  @moduledoc """
  Roles in `mqtt-lens.toml`: bad names and groups, `roles` defined twice, and
  comments after a value (ml-wwz, from ml-1qx.3.1, ml-1qx.3.2, ml-1qx.3.3 and
  ml-1qx.2.2).

  The other rules of the role format are in `MqttLens.ConfigRolesTest`. The full
  set of bad characters is also in `MqttLens.Authz.RoleNamesTest`.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Authz.Role
  alias MqttLens.Config

  @moduletag :tmp_dir

  @base_toml """
  public_host = "lens.example.org"
  check_origin = ["https://lens.example.org"]

  [oidc]
  issuer = "https://id.example.org/realms/lens"
  """

  @base_settings %{
    "public_host" => "lens.example.org",
    "check_origin" => ["https://lens.example.org"],
    "oidc" => %{"issuer" => "https://id.example.org/realms/lens"}
  }

  # Control, bidi and invisible characters: the escape set of MqttLens.Display.
  @unsafe Enum.concat([
            0x00..0x1F,
            0x7F..0x9F,
            0x200B..0x200F,
            0x202A..0x202E,
            0x2066..0x2069,
            [0xFEFF]
          ])

  defp write_secrets(dir) do
    secrets_dir = Path.join(dir, "secrets")
    File.mkdir_p!(secrets_dir)
    File.write!(Path.join(secrets_dir, "secret_key_base"), String.duplicate("k", 70))
    File.write!(Path.join(secrets_dir, "signing_salt"), "signing-salt-from-file")
    File.write!(Path.join(secrets_dir, "encryption_salt"), "encryption-salt-from-file")
    secrets_dir
  end

  defp read(dir, toml) do
    path = Path.join(dir, "mqtt-lens.toml")
    File.write!(path, toml)
    Config.read_settings!(path)
  end

  defp load(dir, toml), do: dir |> read(toml) |> Config.load!(write_secrets(dir))

  # The parser or the validator can refuse the file. The text has no temporary
  # path, because the path has the name of the test.
  defp startup_error(dir, toml), do: error_text(dir, fn -> load(dir, toml) end)

  defp error_text(dir, fun) do
    error = assert_raise Config.Error, fun
    error |> Exception.message() |> String.replace(dir, "")
  end

  defp role_toml(fields \\ []) do
    [name: ~S("r1"), groups: ~S(["/g1"]), allow: ~S(["allowtoken/#"]), deny: ~S(["denytoken/#"])]
    |> Keyword.merge(fields)
    |> Enum.map_join("\n", fn {key, value} -> "#{key} = #{value}" end)
    |> then(&"\n[[roles]]\n#{&1}\n")
  end

  # The role with the bad value is number 2.
  defp two_roles_error(dir, fields),
    do:
      startup_error(
        dir,
        @base_toml <> role_toml() <> role_toml(Keyword.merge([name: ~S("r2")], fields))
      )

  # One headline and one line for the one bad role: a line feed in a name does
  # not make a new line. `word` is the part of the reason that says what is bad.
  defp assert_role_error(message, word, label) do
    assert [_headline, line] = String.split(message, "\n"), "#{label}: #{inspect(message)}"
    assert line =~ "#2", "#{label}: no role number: #{line}"
    assert line =~ word, "#{label}: no reason: #{line}"
    assert_safe_text(message, label)
  end

  defp assert_safe_text(message, label) do
    assert String.valid?(message), "#{label}: the text is not valid UTF-8"

    shown = for cp <- String.to_charlist(message), cp in @unsafe, cp != ?\n, do: cp
    assert shown == [], "#{label}: raw characters #{inspect(shown, charlists: :as_lists)}"

    refute message =~ "allowtoken", "#{label}: the text shows an allow filter"
    refute message =~ "denytoken", "#{label}: the text shows a deny filter"
  end

  # The JSON escape of a character, so that the file has no raw character.
  defp escaped(cp), do: "\\u" <> (cp |> Integer.to_string(16) |> String.pad_leading(4, "0"))

  describe "criterion 2: a bad name or group in the file stops the start" do
    test "blank names", %{tmp_dir: dir} do
      for value <- ["", " ", "   ", ~S(\t), escaped(0xA0), escaped(0x3000)] do
        message = two_roles_error(dir, name: ~s("#{value}"))
        assert_role_error(message, ~r/name/i, "name #{value}")
      end
    end

    test "blank groups, alone and after a good group", %{tmp_dir: dir} do
      for value <- ["", " ", "   ", ~S(\t), escaped(0xA0), escaped(0x3000)],
          groups <- [~s(["#{value}"]), ~s(["/g", "#{value}"])] do
        message = two_roles_error(dir, groups: groups)
        assert_role_error(message, ~r/group/i, "groups #{groups}")
        assert message =~ "r2"
      end
    end

    test "control, bidi and invisible characters in a name", %{tmp_dir: dir} do
      for cp <- @unsafe do
        message = two_roles_error(dir, name: ~s("a#{escaped(cp)}b"))
        assert_role_error(message, ~r/name/i, "name with #{escaped(cp)}")
      end
    end

    test "control, bidi and invisible characters in a group", %{tmp_dir: dir} do
      for cp <- @unsafe do
        message = two_roles_error(dir, groups: ~s(["/g", "/a#{escaped(cp)}b"]))
        assert_role_error(message, ~r/group/i, "group with #{escaped(cp)}")
      end
    end

    test "raw characters that JSON permits in a string", %{tmp_dir: dir} do
      for cp <- [0x7F, 0x85, 0x9B, 0x200B, 0x202E, 0xFEFF] do
        label = escaped(cp)

        message = two_roles_error(dir, name: <<?", "a", cp::utf8, "b", ?">>)
        assert_role_error(message, ~r/name/i, "raw name #{label}")

        message = two_roles_error(dir, groups: <<"[", ?", "/a", cp::utf8, "b", ?", "]">>)
        assert_role_error(message, ~r/group/i, "raw group #{label}")
      end
    end

    test "names that differ only by an invisible character", %{tmp_dir: dir} do
      message = two_roles_error(dir, name: ~s("r1#{escaped(0x200B)}"))
      assert_role_error(message, ~r/name/i, "zero-width space")
    end

    test "a name or a group that is longer than 256 bytes", %{tmp_dir: dir} do
      long = String.duplicate("x", 257)

      assert_role_error(two_roles_error(dir, name: ~s("#{long}")), ~r/name/i, "long name")
      assert_role_error(two_roles_error(dir, groups: ~s(["#{long}"])), ~r/group/i, "long group")
    end

    test "a byte that is not valid UTF-8 in the file", %{tmp_dir: dir} do
      assert_safe_text(two_roles_error(dir, name: <<?", "a", 0xFF, ?">>), "name")
      assert_safe_text(two_roles_error(dir, groups: <<"[", ?", "a", 0xFF, ?", "]">>), "group")
    end

    test "a name or a group that is not valid UTF-8 in the settings map", %{tmp_dir: dir} do
      secrets = write_secrets(dir)
      good = %{"name" => "r1", "groups" => ["/g1"], "allow" => ["allowtoken/#"]}

      for {field, value, word} <- [
            {"name", <<"r2", 0xFF>>, ~r/name/i},
            {"groups", ["/g", <<"/g", 0xFF>>], ~r/group/i}
          ] do
        bad = Map.put(%{good | "name" => "r2"}, field, value)
        settings = Map.put(@base_settings, "roles", [good, bad])
        message = error_text(dir, fn -> Config.load!(settings, secrets) end)
        assert_role_error(message, word, field)
      end
    end

    test "each bad role has its own line with its number", %{tmp_dir: dir} do
      toml =
        @base_toml <>
          role_toml(name: ~S(" ")) <> role_toml(name: ~S("ok")) <> role_toml(groups: ~S([""]))

      message = startup_error(dir, toml)
      assert [_headline, first, third] = String.split(message, "\n")
      assert first =~ "#1"
      assert first =~ ~r/name/i
      assert third =~ "#3"
      assert third =~ ~r/group/i
    end
  end

  describe "criterion 3: usual names and groups load as today" do
    test "each value loads and is not changed", %{tmp_dir: dir} do
      values = [
        "dev-read",
        "ops_read_all",
        "team:ops",
        "v1.2",
        "Dev Read All",
        "/mqtt-lens/dev",
        "/mqtt lens/dev team",
        "équipe-développement",
        "Ομάδα λειτουργίας",
        "開発",
        String.duplicate("x", 256)
      ]

      toml = Enum.map_join(values, &role_toml(name: ~s("#{&1}"), groups: ~s(["/a", "#{&1}"])))

      assert %{roles: roles} = load(dir, @base_toml <> toml)
      assert Enum.map(roles, & &1.name) == values
      assert Enum.map(roles, & &1.groups) == Enum.map(values, &["/a", &1])
    end
  end

  describe "criterion 4: a key roles before the first [[roles]] header" do
    test "an empty list is refused and the error names the key", %{tmp_dir: dir} do
      for line <- ["roles = []", "roles=[ ]", "roles = [] # none"] do
        message = startup_error(dir, line <> "\n" <> @base_toml <> role_toml())
        assert message =~ "roles", "#{line}: #{message}"
      end
    end

    test "an empty list directly before the header is refused", %{tmp_dir: dir} do
      # No other table is between the key and the header.
      message = startup_error(dir, "roles = []\n" <> role_toml())
      assert message =~ ~r/roles\b.*\btwice/, message
    end

    test "each other value is refused", %{tmp_dir: dir} do
      for value <- [~S(["x"]), ~S(["x", "y"]), "[1]", ~S("x"), "5", "true"] do
        startup_error(dir, "roles = #{value}\n" <> @base_toml <> role_toml())
      end
    end

    test "[[roles]] tables with no such key load as today", %{tmp_dir: dir} do
      toml =
        "# roles = []\n" <>
          @base_toml <> role_toml() <> role_toml(name: ~S("r2")) <> role_toml(name: ~S("r3"))

      settings = read(dir, toml)
      assert settings |> Map.keys() |> Enum.sort() == ~w(check_origin oidc public_host roles)
      assert Enum.map(settings["roles"], & &1["name"]) == ["r1", "r2", "r3"]

      assert %{roles: [%Role{name: "r1"}, %Role{name: "r2"}, %Role{name: "r3"}]} = load(dir, toml)
    end
  end

  describe "criterion 5: a comment after a value keeps the exact filters" do
    # {label, value and comment in the file, filters}
    @commented [
      {"a # in the string", ~S(["secret/#"] # c), ["secret/#"]},
      {"no space before the comment", ~S(["secret/#"]# c), ["secret/#"]},
      {"a # in each string", ~S(["secret/#", "x/#", "#"] # c), ["secret/#", "x/#", "#"]},
      {"quotes and brackets in the comment", ~S(["secret/#"] # not "y/#"], ["z/#"]),
       ["secret/#"]},
      {"a # in the comment", ~S(["secret/#", "x/#"] # a # b), ["secret/#", "x/#"]},
      {"a # after an escaped quote", ~S(["a\"/#", "x/#"] # c), [~S(a"/#), "x/#"]},
      {"an escaped quote at the end", ~S(["a\"", "x/#"] # c), [~S(a"), "x/#"]},
      {"two escaped quotes", ~S(["\"a\"/#", "x/#"] # c), [~S("a"/#), "x/#"]},
      {"an escaped backslash at the end", ~S(["a\\", "secret/#"] # c), ["a\\", "secret/#"]},
      {"two escaped backslashes at the end", ~S(["a\\\\", "secret/#"] # c),
       ["a\\\\", "secret/#"]},
      {"an escaped backslash and an escaped quote", ~S(["a\\\"/#", "x/#"] # c),
       [~S(a\"/#), "x/#"]},
      {"unicode escapes of # and of the quote", ~S(["x/\u0023", "\u0022/#"] # c),
       ["x/#", ~S("/#)]},
      {"an empty list", ~S([] # "x/#"), []}
    ]

    for {label, value, filters} <- @commented do
      test "allow and deny: #{label}", %{tmp_dir: dir} do
        value = unquote(value)
        filters = unquote(filters)

        assert %{roles: [role]} = load(dir, @base_toml <> role_toml(deny: value))
        assert role.deny == filters
        assert role.allow == ["allowtoken/#"]

        assert %{roles: [role]} = load(dir, @base_toml <> role_toml(allow: value))
        assert role.allow == filters
        assert role.deny == ["denytoken/#"]
      end
    end

    test "a # in a name and in a group stays", %{tmp_dir: dir} do
      toml = role_toml(name: ~S("team #1" # c), groups: ~S(["/g#1", "/g \"#2"] # c))
      assert %{roles: [role]} = load(dir, @base_toml <> toml)
      assert role.name == "team #1"
      assert role.groups == ["/g#1", ~S(/g "#2)]
    end

    test "[[roles]] # comment is refused as today", %{tmp_dir: dir} do
      for header <- ["[[roles]] # comment", "[[roles]]# comment", "[[roles]] #"] do
        toml = @base_toml <> String.replace(role_toml(), "[[roles]]", header)
        message = error_text(dir, fn -> read(dir, toml) end)
        assert message =~ "unsupported table header", "#{header}: #{message}"
      end
    end
  end

  describe "criterion 6: the filters of a loaded role are not in a text" do
    test "inspect of the loaded configuration shows no filter", %{tmp_dir: dir} do
      config = load(dir, @base_toml <> role_toml())
      assert [%Role{allow: ["allowtoken/#"], deny: ["denytoken/#"]}] = config.roles

      text = inspect(config, limit: :infinity, printable_limit: :infinity)
      assert text =~ ~s("r1")
      assert text =~ ~s("/g1")
      refute text =~ "allowtoken"
      refute text =~ "denytoken"
    end

    test "an error text shows no filter", %{tmp_dir: dir} do
      # Two equal names, an unknown key and an empty list of groups.
      for second <- [
            role_toml(),
            role_toml(name: ~S("r2"), colour: ~S("red")),
            role_toml(name: ~S("r2"), groups: "[]")
          ] do
        assert_safe_text(startup_error(dir, @base_toml <> role_toml() <> second), second)
      end
    end

    test "a Role struct in the settings map shows no filter in the error", %{tmp_dir: dir} do
      role = %Role{name: "r1", groups: ["/g1"], allow: ["allowtoken/#"], deny: ["denytoken/#"]}
      secrets = write_secrets(dir)

      for roles <- [[role], role] do
        settings = Map.put(@base_settings, "roles", roles)
        assert_safe_text(error_text(dir, fn -> Config.load!(settings, secrets) end), "struct")
      end
    end
  end

  describe "criterion 7: a # after a value starts a comment" do
    test "a stray quote after the list is part of the comment (TOML)", %{tmp_dir: dir} do
      assert %{roles: [role]} = load(dir, @base_toml <> role_toml(deny: ~S(["secret/"]#"])))
      assert role.deny == ["secret/"]
    end

    test "the doc of read_settings! says it" do
      {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Config)

      doc =
        Enum.find_value(docs, fn
          {{:function, :read_settings!, 1}, _, _, %{"en" => doc}, _} -> doc
          _other -> nil
        end)

      assert is_binary(doc)
      sentences = String.split(doc, ~r/\.\s/)

      assert Enum.any?(sentences, &(&1 =~ "#" and &1 =~ ~r/\bvalue\b/ and &1 =~ ~r/\bcomment\b/)),
             "no sentence says that # after a value starts a comment: #{doc}"
    end
  end
end
