defmodule MqttLens.Authz.RoleInvisibleNamesTest do
  @moduledoc """
  The refused characters of a role name and of a group are the characters that
  `MqttLens.Display.sanitize/1` shows as an escape (ml-gz8).

  Contract under test:

    * A code point that `Display.sanitize/1` (topic mode) changes is refused in a
      name and in a group. The fault is `:control_character` for a control
      character (C0, DEL, C1) and `:invisible_character` for all others.
    * A code point that `Display.sanitize/1` does not change is accepted.
    * The sequence of the checks does not change: length, UTF-8, blank, characters.
      The first refused character gives the fault.
    * The fault is a closed value with no part of the input.

  The full comparison uses `Display` on purpose: a later change of only one of the
  two sets fails here. `MqttLens.DisplayInvisibleTest` compares the set of `Display`
  with the Unicode data.

  All invisible characters are numbers or escapes, so this file has only visible
  characters. The other rules are in `MqttLens.Authz.RoleNamesTest`.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Authz
  alias MqttLens.Authz.Role
  alias MqttLens.Config
  alias MqttLens.Display

  @max_bytes 256
  # Code points of at most 4 bytes: 60 of them and two letters fit in one text.
  @pack 60

  # Unicode category Cc.
  @control Enum.concat(0x00..0x1F, 0x7F..0x9F)

  # One or two code points of each range that the display set has and that the
  # rule before ml-gz8 did not have.
  @added [
    0x00AD,
    0x034F,
    0x061C,
    0x115F,
    0x1160,
    0x17B4,
    0x180B,
    0x180F,
    0x2060,
    0x2065,
    0x206A,
    0x206F,
    0x3164,
    0xFE00,
    0xFE0F,
    0xFFA0,
    0xFFF0,
    0x1BCA0,
    0x1D173,
    0xE0001,
    0xE0061,
    0xE01EF,
    0xE0FFF
  ]

  # White space that the display does not escape: good inside a text only.
  @spaces Enum.concat([
            [0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000],
            0x2000..0x200A
          ])

  setup_all do
    %{escaped: Enum.filter(all_code_points(), &escaped?/1)}
  end

  # Without the surrogates: they are not in UTF-8.
  defp all_code_points, do: Enum.concat(0x0000..0xD7FF, 0xE000..0x10FFFF)

  defp escaped?(cp), do: Display.sanitize(<<cp::utf8>>) != <<cp::utf8>>

  defp role_map(field, text) do
    base = %{"name" => "dev", "groups" => ["/dev"], "allow" => ["a/#"], "deny" => []}
    Map.put(base, field, if(field == "groups", do: ["/a", text], else: text))
  end

  # :ok, or the fault of the text. An unexpected shape stays as it is, so that a
  # comparison with a fault fails.
  defp fault(field, text) do
    tag = if field == "groups", do: :bad_groups, else: :bad_name

    case Role.new(role_map(field, text)) do
      {:ok, _role} -> :ok
      {:error, {^tag, fault}} -> fault
      other -> other
    end
  end

  # The letters keep the text from being blank.
  defp inside(cps), do: "a" <> List.to_string(cps) <> "b"

  defp expected_fault(cp) when cp in @control, do: :control_character
  defp expected_fault(_cp), do: :invisible_character

  # All code points that the role refuses. One check reads many code points, because
  # one check for each of the 1 112 064 code points takes some seconds.
  defp refused(field) do
    all_code_points()
    |> Enum.chunk_every(@pack)
    |> Enum.reject(&(fault(field, inside(&1)) == :ok))
    |> Enum.concat()
    |> Enum.reject(&(fault(field, inside([&1])) == :ok))
  end

  # Fails with the number of the wrong items and the first ones only.
  defp assert_none([], _label), do: :ok

  defp assert_none(wrong, label),
    do: flunk("#{label}: #{length(wrong)}, first: #{inspect(Enum.take(wrong, 5))}")

  defp u(cp), do: "U+" <> (cp |> Integer.to_string(16) |> String.pad_leading(4, "0"))

  for field <- ["name", "groups"] do
    describe "criterion 1, #{field}:" do
      test "a character that the display escapes is refused at each place", %{escaped: escaped} do
        wrong =
          for cp <- escaped,
              text <- [<<cp::utf8, "ab">>, <<"a", cp::utf8, "b">>, <<"ab", cp::utf8>>],
              fault = fault(unquote(field), text),
              fault != expected_fault(cp),
              uniq: true,
              do: {u(cp), fault}

        assert_none(wrong, "code points with a wrong result")
      end

      test "examples of the added characters are refused" do
        for cp <- @added do
          assert {u(cp), fault(unquote(field), inside([cp]))} == {u(cp), :invisible_character}
        end
      end

      test "a text of only one added character is refused" do
        for cp <- @added do
          assert {u(cp), fault(unquote(field), <<cp::utf8>>)} == {u(cp), :invisible_character}
        end
      end

      test "an added character at the end of a text of the maximum length is refused" do
        text = String.duplicate("n", @max_bytes - 3) <> "\u3164"
        assert byte_size(text) == @max_bytes
        assert fault(unquote(field), text) == :invisible_character
      end

      test "the first refused character gives the fault" do
        for cp <- [0x200B | @added] do
          assert {u(cp), fault(unquote(field), inside([cp, 0x01]))} ==
                   {u(cp), :invisible_character}

          assert {u(cp), fault(unquote(field), inside([0x01, cp]))} == {u(cp), :control_character}
        end
      end
    end

    describe "criterion 2, #{field}:" do
      test "the refused set and the display escape set are equal", %{escaped: escaped} do
        refused = refused(unquote(field))
        assert Enum.all?(@control ++ @added, &(&1 in escaped))

        assert_none(
          Enum.map(escaped -- refused, &u/1),
          "code points that the display escapes and the role accepts"
        )

        assert_none(
          Enum.map(refused -- escaped, &u/1),
          "code points that the display does not escape and the role refuses"
        )
      end
    end

    describe "criterion 3, #{field}:" do
      test "a text of only white space is blank, and white space in a text is accepted" do
        for cp <- @spaces do
          assert {u(cp), fault(unquote(field), <<cp::utf8>>)} == {u(cp), :blank}
          assert {u(cp), fault(unquote(field), <<cp::utf8, cp::utf8>>)} == {u(cp), :blank}
          assert {u(cp), fault(unquote(field), inside([cp]))} == {u(cp), :ok}
        end

        assert fault(unquote(field), "") == :blank
        for text <- ["\t", "\n", "\t\r\n "], do: assert(fault(unquote(field), text) == :blank)
      end

      test "the length and the UTF-8 checks come before the character check" do
        for cp <- [0x01, 0x200B, 0x3164] do
          bad = <<cp::utf8>>
          long = bad <> String.duplicate("n", @max_bytes)

          assert {u(cp), fault(unquote(field), long)} == {u(cp), :too_long}
          assert {u(cp), fault(unquote(field), bad <> <<0xFF>>)} == {u(cp), :invalid_utf8}
        end
      end

      test "visible text is accepted and not changed" do
        for text <- [
              "équipe-développement",
              "Cre\u0300me",
              "Ομάδα λειτουργίας",
              "मापन",
              "온도",
              "開発",
              "ops 🔥",
              # The display text of an escape is itself visible text.
              "dev⟨U+200B⟩",
              "dev⟨0xFF⟩"
            ] do
          map = role_map(unquote(field), text)
          assert {:ok, role} = Role.new(map)
          assert {role.name, role.groups} == {map["name"], map["groups"]}
        end
      end
    end
  end

  describe "criterion 1: a role that new/1 did not check" do
    test "gives no access with an added character in the name or in a group" do
      good = %Role{name: "dev", groups: ["/dev"], allow: ["#"], deny: []}
      assert Authz.roles_for_groups([good], ["/dev"]) == ["dev"]

      for cp <- @added do
        hidden = <<"/dev", cp::utf8>>

        for {bad, reason} <- [
              {%{good | name: hidden}, {:bad_name, :invisible_character}},
              {%{good | groups: ["/dev", hidden]}, {:bad_groups, :invisible_character}}
            ] do
          assert {u(cp), Role.check(bad)} == {u(cp), {:error, reason}}
          assert Authz.roles_for_groups([good, bad], ["/dev", hidden]) == [], u(cp)
          refute Authz.visible?(Authz.compile([good, bad], ["/dev", hidden]), "a/b"), u(cp)
        end
      end
    end
  end

  describe "criterion 4: the start of the configuration" do
    @describetag :tmp_dir

    # The error text of a configuration with one good role and one bad role.
    defp startup_error(dir, field, value) do
      for name <- ["secret_key_base", "signing_salt", "encryption_salt"],
          do: File.write!(Path.join(dir, name), String.duplicate("k", 70))

      good = %{"name" => "r1", "groups" => ["/g1"], "allow" => ["a/#"]}

      settings = %{
        "public_host" => "lens.example.org",
        "check_origin" => ["https://lens.example.org"],
        "oidc" => %{"issuer" => "https://id.example.org/realms/lens"},
        "roles" => [good, Map.put(%{good | "name" => "r2"}, field, value)]
      }

      error = assert_raise Config.Error, fn -> Config.load!(settings, dir) end
      assert [_headline, line] = error |> Exception.message() |> String.split("\n")
      line
    end

    test "a bad group stops the start and the text has no part of the group", %{tmp_dir: dir} do
      for cp <- @added do
        line = startup_error(dir, "groups", ["/g", <<"/hidden", cp::utf8>>])

        assert line =~ "#2"
        assert line =~ "{:bad_groups, :invisible_character}"
        refute line =~ "hidden"
        refute line =~ <<cp::utf8>>, u(cp)
      end
    end

    # The text names the role, so only the number and the reason are checked here.
    test "a bad name stops the start", %{tmp_dir: dir} do
      for cp <- @added do
        line = startup_error(dir, "name", <<"r1", cp::utf8>>)

        assert line =~ "#2"
        assert line =~ "{:bad_name, :invisible_character}"
      end
    end
  end
end
