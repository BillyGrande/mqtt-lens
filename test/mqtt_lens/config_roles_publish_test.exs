defmodule MqttLens.ConfigRolesPublishTest do
  @moduledoc """
  The role key `publish` in `mqtt-lens.toml` (ml-orl.2, criterion 5).

  Spec: features/publish.md, rules P1.2 and P2.1. Sending is not in the app, so a role
  with a `publish` list that is not empty stops the start. The error is one line for each
  such role. It names the role, its number and the key `publish`, and it shows no filter.

  `MqttLens.ConfigRolesTest` (criterion 5) also needs the text `bad_keys` in this error.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role
  alias MqttLens.Config

  @moduletag :tmp_dir

  @settings %{
    "public_host" => "lens.example.org",
    "check_origin" => ["https://lens.example.org"],
    "oidc" => %{"issuer" => "https://id.example.org/realms/lens"}
  }

  @base_toml """
  public_host = "lens.example.org"
  check_origin = ["https://lens.example.org"]

  [oidc]
  issuer = "https://id.example.org/realms/lens"
  """

  @role %{"name" => "r1", "groups" => ["/g1"], "allow" => ["allowtoken/#"], "deny" => []}

  defp secrets(dir) do
    path = Path.join(dir, "secrets")
    File.mkdir_p!(path)
    File.write!(Path.join(path, "secret_key_base"), String.duplicate("k", 70))
    File.write!(Path.join(path, "signing_salt"), "signing-salt-from-file")
    File.write!(Path.join(path, "encryption_salt"), "encryption-salt-from-file")
    path
  end

  defp load(dir, roles), do: Config.load!(Map.put(@settings, "roles", roles), secrets(dir))

  # The lines of the error after the headline. No line has the temporary path, because
  # the path has the name of the test.
  defp error_lines(dir, fun) do
    error = assert_raise Config.Error, fun
    text = error |> Exception.message() |> String.replace(dir, "")
    refute text =~ "publishtoken", "the error shows a publish filter: #{text}"
    refute text =~ "allowtoken", "the error shows an allow filter: #{text}"
    [_headline | lines] = String.split(text, "\n")
    lines
  end

  defp with_publish(name, publish), do: Map.merge(@role, %{"name" => name, "publish" => publish})

  test "a list that is not empty stops the start and the error names role and key",
       %{tmp_dir: dir} do
    for publish <- [["publishtoken/a"], ["publishtoken/+/set", "publishtoken/b"]] do
      assert [line] = error_lines(dir, fn -> load(dir, [@role, with_publish("r2", publish)]) end)
      assert line =~ ~s("r2")
      assert line =~ "#2"
      assert line =~ ~r/\bpublish\b/
    end
  end

  test "the same with a file", %{tmp_dir: dir} do
    path = Path.join(dir, "mqtt-lens.toml")

    File.write!(path, """
    #{@base_toml}
    [[roles]]
    name    = "lab-tester"
    groups  = ["/mqtt-lens/lab-testers"]
    allow   = ["allowtoken/#"]
    deny    = []
    publish = ["publishtoken/+/set"]
    """)

    assert [line] =
             error_lines(dir, fn ->
               path |> Config.read_settings!() |> Config.load!(secrets(dir))
             end)

    assert line =~ ~s("lab-tester")
    assert line =~ ~r/\bpublish\b/
  end

  test "each role with a publish list has its own line", %{tmp_dir: dir} do
    roles = [with_publish("r1", ["publishtoken/a"]), with_publish("r2", ["publishtoken/a"])]
    assert [first, second] = error_lines(dir, fn -> load(dir, roles) end)

    for {line, name} <- [{first, "r1"}, {second, "r2"}] do
      assert line =~ name
      assert line =~ ~r/\bpublish\b/
    end
  end

  test "a value that breaks P1.2 stops the start and the error names the key", %{tmp_dir: dir} do
    many = for i <- 1..33, do: "publishtoken/#{i}"

    for publish <- [
          ["publishtoken/#"],
          ["+/publishtoken"],
          ["$publishtoken/a"],
          ["publishtoken+"],
          [""],
          [5],
          "publishtoken/a",
          true,
          many
        ] do
      assert [line] = error_lines(dir, fn -> load(dir, [with_publish("r1", publish)]) end)
      assert line =~ "r1"
      assert line =~ ~r/\bpublish\b/, inspect(publish)
    end
  end

  test "a role with no publish key starts, reads as before and sends nothing", %{tmp_dir: dir} do
    assert %{roles: [%Role{} = role] = roles} = load(dir, [@role])
    assert role.publish == []
    assert MqttLens.Authz.visible?(MqttLens.Authz.compile(roles, ["/g1"]), "allowtoken/a")

    scope = PublishScope.compile(roles, ["/g1"])
    assert PublishScope.permits?(scope, "allowtoken/a") == false
  end
end
