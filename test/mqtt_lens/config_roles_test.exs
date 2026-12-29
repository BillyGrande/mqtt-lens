defmodule MqttLens.ConfigRolesTest do
  @moduledoc """
  Roles in `mqtt-lens.toml` (ml-1qx.3).

  Specs: features/authorization.md (Model, Role format and publish),
  architecture/deployment.md#configuration-and-secrets.

  Contract under test:

    * `Config.read_settings!/1` reads `[[roles]]` array-of-tables headers into
      `settings["roles"]`, a list of maps in file order. Any other `[[x]]`
      header raises `Config.Error`. Duplicate keys in one `[[roles]]` raise.
    * `Config.load!/2` returns `roles:` with a list of `MqttLens.Authz.Role`
      structs in file order. `deny` defaults to `[]`. Each role is built with
      `Role.new/1`. Any error raises `Config.Error` with the role name and the
      reason.
    * No `[[roles]]` gives `roles: []`. Startup works.
    * Prod `config/runtime.exs` puts the list in `:mqtt_lens, :roles`.
    * With no `[publish]` table, a `publish` list that is not empty stops the start with the
      text `bad_keys`. An empty list starts (features/publish.md, P1.2 and P2.1; owner
      decision 2026-12-29).
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Authz.Role
  alias MqttLens.Config

  @project_root Path.expand("../..", __DIR__)
  @runtime_exs Path.join(@project_root, "config/runtime.exs")

  @base_toml """
  public_host = "lens.example.org"
  check_origin = ["https://lens.example.org"]

  [oidc]
  issuer = "https://id.example.org/realms/lens"
  """

  # A valid [broker] table (same values as test/support/image/mqtt-lens.toml),
  # only for the prod runtime.exs tests (ml-mna.2, Round 4: test data only).
  # [oidc] stays the last table of @base_toml.
  @broker_toml """
  [broker]
  host = "broker.test"
  username = "mqtt-lens"
  """

  # ml-afc.3 (test data only): prod config/runtime.exs requires the [oidc]
  # client keys. write_toml/2 writes a fake client secret to the temp dir and
  # puts its path in place of @client_secret_file.
  @client_secret_file "<oidc-client-secret-file>"
  @oidc_client_toml """
  client_id = "mqtt-lens"
  client_secret_file = "#{@client_secret_file}"
  """

  @prod_base_toml @base_toml <> @oidc_client_toml <> "\n" <> @broker_toml

  @two_roles """
  [[roles]]
  name   = "dev-read"
  groups = ["/mqtt-lens/dev"]
  allow  = ["telemetry/dev/#", "events/dev/#"]
  deny   = ["events/dev/secrets/#"]

  [[roles]]
  name   = "ops-read-all"
  groups = ["00000000-0000-0000-0000-000000000001"]
  allow  = ["#"]
  deny   = []
  """

  defp write_secrets(dir) do
    secrets_dir = Path.join(dir, "secrets")
    File.mkdir_p!(secrets_dir)
    File.write!(Path.join(secrets_dir, "secret_key_base"), String.duplicate("k", 70))
    File.write!(Path.join(secrets_dir, "signing_salt"), "signing-salt-from-file")
    File.write!(Path.join(secrets_dir, "encryption_salt"), "encryption-salt-from-file")
    File.write!(Path.join(secrets_dir, "mqtt_password"), "mqtt-password-example")
    secrets_dir
  end

  defp write_toml(dir, content) do
    path = Path.join(dir, "mqtt-lens.toml")
    secret_path = Path.join(dir, "oidc_client_secret")
    File.write!(secret_path, "fake-oidc-client-secret-roles-test\n")
    File.write!(path, String.replace(content, @client_secret_file, secret_path))
    path
  end

  defp read(dir, roles_toml),
    do: dir |> write_toml(@base_toml <> "\n" <> roles_toml) |> Config.read_settings!()

  defp load(dir, roles_toml), do: Config.load!(read(dir, roles_toml), write_secrets(dir))

  defp load_empty(dir),
    do: Config.load!(Config.read_settings!(write_toml(dir, @base_toml)), write_secrets(dir))

  # Either the parser or the validator may reject the file. Both stop startup.
  defp startup_error(dir, roles_toml) do
    error =
      assert_raise Config.Error, fn ->
        dir |> read(roles_toml) |> Config.load!(write_secrets(dir))
      end

    Exception.message(error)
  end

  defp role_toml(overrides \\ %{}, drop \\ []) do
    base = %{
      "name" => ~s("r1"),
      "groups" => ~s(["g1"]),
      "allow" => ~s(["a/#"]),
      "deny" => ~s(["a/secret/#"])
    }

    body =
      base
      |> Map.merge(overrides)
      |> Map.drop(drop)
      |> Enum.sort()
      |> Enum.map_join("\n", fn {k, v} -> "#{k} = #{v}" end)

    "[[roles]]\n" <> body <> "\n"
  end

  defp read_prod_runtime(config_path, secrets_dir) do
    vars = ~w(MQTT_LENS_CONFIG MQTT_LENS_SECRETS_DIR PHX_SERVER)
    saved = Map.new(vars, &{&1, System.get_env(&1)})

    try do
      System.delete_env("PHX_SERVER")
      System.put_env("MQTT_LENS_CONFIG", config_path)
      System.put_env("MQTT_LENS_SECRETS_DIR", secrets_dir)
      ConfigReader.read!(@runtime_exs, env: :prod, target: :host)
    after
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end
  end

  describe "criterion 1: two [[roles]] tables load into two Role structs in order" do
    test "read_settings! gives a list of maps in file order", %{tmp_dir: dir} do
      settings = read(dir, @two_roles)

      assert [
               %{
                 "name" => "dev-read",
                 "groups" => ["/mqtt-lens/dev"],
                 "deny" => ["events/dev/secrets/#"]
               },
               %{"name" => "ops-read-all", "allow" => ["#"], "deny" => []}
             ] = settings["roles"]

      assert settings["oidc"] == %{"issuer" => "https://id.example.org/realms/lens"}
    end

    test "load! returns two Role structs in order", %{tmp_dir: dir} do
      assert %{roles: roles} = load(dir, @two_roles)

      assert [
               %Role{
                 name: "dev-read",
                 groups: ["/mqtt-lens/dev"],
                 allow: ["telemetry/dev/#", "events/dev/#"],
                 deny: ["events/dev/secrets/#"]
               },
               %Role{
                 name: "ops-read-all",
                 groups: ["00000000-0000-0000-0000-000000000001"],
                 allow: ["#"],
                 deny: []
               }
             ] = roles
    end

    test "the order of the file is kept for more roles", %{tmp_dir: dir} do
      toml = Enum.map_join(~w(c a b), "\n", &role_toml(%{"name" => ~s("#{&1}")}))
      assert %{roles: roles} = load(dir, toml)
      assert Enum.map(roles, & &1.name) == ["c", "a", "b"]
    end

    test "deny defaults to an empty list", %{tmp_dir: dir} do
      assert %{roles: [%Role{deny: []}]} = load(dir, role_toml(%{}, ["deny"]))
    end

    test "loaded roles work with Authz", %{tmp_dir: dir} do
      %{roles: roles} = load(dir, @two_roles)
      scope = MqttLens.Authz.compile(roles, ["/mqtt-lens/dev"])
      assert MqttLens.Authz.visible?(scope, "telemetry/dev/x")
      refute MqttLens.Authz.visible?(scope, "events/dev/secrets/x")
      refute MqttLens.Authz.visible?(scope, "other/x")
    end

    test "the same key in two different [[roles]] tables is not a duplicate", %{tmp_dir: dir} do
      assert %{roles: [_, _]} =
               load(dir, role_toml() <> "\n" <> role_toml(%{"name" => ~s("r2")}))
    end
  end

  describe "no roles: startup works, deny by default" do
    test "no [[roles]] gives an empty list", %{tmp_dir: dir} do
      assert %{roles: []} = load_empty(dir)
    end

    test "settings map with no roles key gives an empty list", %{tmp_dir: dir} do
      settings = %{
        "public_host" => "lens.example.org",
        "check_origin" => ["https://lens.example.org"],
        "oidc" => %{"issuer" => "https://id.example.org/realms/lens"}
      }

      assert %{roles: []} = Config.load!(settings, write_secrets(dir))
    end

    test "every user sees nothing", %{tmp_dir: dir} do
      %{roles: roles} = load_empty(dir)
      scope = MqttLens.Authz.compile(roles, ["any"])
      refute MqttLens.Authz.visible?(scope, "a/b")
    end
  end

  describe "criterion 2: startup fails with a clear error" do
    test "invalid allow filter names the role and the reason", %{tmp_dir: dir} do
      message = startup_error(dir, role_toml(%{"allow" => ~s(["a/#/b"])}))
      assert message =~ "r1"
      assert message =~ "misplaced_hash"
    end

    test "invalid deny filter names the role and the reason", %{tmp_dir: dir} do
      message = startup_error(dir, role_toml(%{"deny" => ~s(["a/#/b"])}))
      assert message =~ "r1"
      assert message =~ "misplaced_hash"
    end

    test "empty filter and wildcard misuse raise", %{tmp_dir: dir} do
      for bad <- [~s([""]), ~s(["a/b+"]), ~s(["a/+b"])] do
        assert startup_error(dir, role_toml(%{"allow" => bad})) =~ "r1"
      end
    end

    test "unknown role key", %{tmp_dir: dir} do
      message = startup_error(dir, role_toml(%{"colour" => ~s("red")}))
      assert message =~ "r1"
      assert message =~ "bad_keys"
    end

    test "missing name, groups or allow key", %{tmp_dir: dir} do
      for key <- ["name", "groups", "allow"] do
        assert startup_error(dir, role_toml(%{}, [key])) =~ ~r/role|bad_keys|#{key}/
      end
    end

    test "duplicate role name names the role", %{tmp_dir: dir} do
      message = startup_error(dir, role_toml() <> "\n" <> role_toml())
      assert message =~ "r1"
      assert message =~ ~r/duplicate|twice/i
    end

    test "empty groups", %{tmp_dir: dir} do
      message = startup_error(dir, role_toml(%{"groups" => "[]"}))
      assert message =~ "r1"
      assert message =~ ~r/groups/
    end

    test "non-string group", %{tmp_dir: dir} do
      for bad <- [~s(["g1", 5]), ~s([true]), ~s([1])] do
        message = startup_error(dir, role_toml(%{"groups" => bad}))
        assert message =~ "r1"
        assert message =~ ~r/groups/
      end
    end

    test "empty or non-string name", %{tmp_dir: dir} do
      for bad <- [~s(""), "5", "true", ~s(["x"])] do
        assert startup_error(dir, role_toml(%{"name" => bad})) =~ ~r/name/
      end
    end

    test "allow or deny that is not a list", %{tmp_dir: dir} do
      assert startup_error(dir, role_toml(%{"allow" => ~s("a/#")})) =~ "r1"
      assert startup_error(dir, role_toml(%{"deny" => ~s("a/#")})) =~ "r1"
    end

    test "[[other]] header raises", %{tmp_dir: dir} do
      path = write_toml(dir, @base_toml <> "\n[[other]]\nname = \"x\"\n")
      error = assert_raise Config.Error, fn -> Config.read_settings!(path) end
      assert Exception.message(error) =~ "other"
    end

    test "[[other]] header raises also after a roles table", %{tmp_dir: dir} do
      path = write_toml(dir, @base_toml <> "\n" <> role_toml() <> "\n[[oidc]]\nissuer = \"x\"\n")
      assert_raise Config.Error, fn -> Config.read_settings!(path) end
    end

    test "duplicate key inside one [[roles]] raises, with a line number", %{tmp_dir: dir} do
      path = write_toml(dir, @base_toml <> "\n" <> role_toml() <> "name = \"again\"\n")
      error = assert_raise Config.Error, fn -> Config.read_settings!(path) end
      assert Exception.message(error) =~ ~r/name.*twice|twice.*name/
      assert Exception.message(error) =~ ~r/:\d+/
    end

    test "[[roles]] together with a [roles] table raises", %{tmp_dir: dir} do
      for toml <- [
            "[roles]\nname = \"x\"\n\n" <> role_toml(),
            role_toml() <> "\n[roles]\nname = \"x\"\n"
          ] do
        path = write_toml(dir, @base_toml <> "\n" <> toml)
        assert_raise Config.Error, fn -> Config.read_settings!(path) end
      end
    end

    test "roles set to a wrong shape raises", %{tmp_dir: dir} do
      settings = %{
        "public_host" => "lens.example.org",
        "check_origin" => ["https://lens.example.org"],
        "oidc" => %{"issuer" => "https://id.example.org/realms/lens"}
      }

      secrets = write_secrets(dir)

      for bad <- ["x", 5, %{"name" => "x"}, [1], ["x"], [%{"name" => "x"}]] do
        assert_raise Config.Error, fn ->
          Config.load!(Map.put(settings, "roles", bad), secrets)
        end
      end
    end

    test "malformed array-of-tables headers raise", %{tmp_dir: dir} do
      for header <- ["[[roles]", "[roles]]", "[[ roles ]]", "[[]]", "[[roles]] x"] do
        path = write_toml(dir, @base_toml <> "\n" <> header <> "\nname = \"x\"\n")
        assert_raise Config.Error, fn -> Config.read_settings!(path) end
      end
    end

    test "a top-level roles value (not a table) raises", %{tmp_dir: dir} do
      path = write_toml(dir, "roles = [\"x\"]\n" <> @base_toml)
      settings = Config.read_settings!(path)
      assert_raise Config.Error, fn -> Config.load!(settings, write_secrets(dir)) end
    end

    test "error messages never contain secret values", %{tmp_dir: dir} do
      message = startup_error(dir, role_toml(%{"allow" => ~s(["a/#/b"])}))
      refute message =~ String.duplicate("k", 70)
      refute message =~ "signing-salt-from-file"
      refute message =~ "encryption-salt-from-file"
    end

    test "an unknown top-level key still raises", %{tmp_dir: dir} do
      settings = dir |> read(role_toml()) |> Map.put("role", [])

      assert_raise Config.Error, ~r/unknown setting role/, fn ->
        Config.load!(settings, write_secrets(dir))
      end
    end
  end

  describe "criterion 5: the reserved key publish stops startup" do
    test "a [[roles]] table with publish is rejected with bad_keys", %{tmp_dir: dir} do
      message = startup_error(dir, role_toml(%{"publish" => ~s(["commands/dev/+/reset"])}))
      assert message =~ "r1"
      assert message =~ "bad_keys"
    end

    # Owner decision 2026-12-29 (ml-orl.3): the app starts. Before, this list stopped it.
    test "an empty publish list starts and gives no permission to send", %{tmp_dir: dir} do
      assert %{roles: [%Role{name: "r1", publish: []}]} =
               load(dir, role_toml(%{"publish" => "[]"}))
    end

    test "the planned example from authorization.md is rejected", %{tmp_dir: dir} do
      toml = """
      [[roles]]
      name    = "dev-operator"
      groups  = ["/mqtt-lens/dev-operators"]
      allow   = ["telemetry/dev/#"]
      deny    = []
      publish = ["commands/dev/+/reset"]
      """

      message = startup_error(dir, toml)
      assert message =~ "dev-operator"
      assert message =~ "bad_keys"
    end
  end

  describe "criterion 6: the format matches authorization.md" do
    test "the Model example of authorization.md loads as it is", %{tmp_dir: dir} do
      spec = File.read!(Path.join(@project_root, "specs/features/authorization.md"))
      [_, toml] = Regex.run(~r/## Model.*?```toml\n(.*?)```/s, spec)
      assert %{roles: [%Role{name: "dev-read"}, %Role{name: "ops-read-all"}]} = load(dir, toml)
    end

    test "roles equal the result of Role.new/1", %{tmp_dir: dir} do
      %{roles: [first | _]} = load(dir, @two_roles)

      assert {:ok, ^first} =
               Role.new(%{
                 "name" => "dev-read",
                 "groups" => ["/mqtt-lens/dev"],
                 "allow" => ["telemetry/dev/#", "events/dev/#"],
                 "deny" => ["events/dev/secrets/#"]
               })
    end

    test "group match is exact and case-sensitive", %{tmp_dir: dir} do
      %{roles: roles} = load(dir, @two_roles)
      assert MqttLens.Authz.roles_for_groups(roles, ["/MQTT-LENS/DEV"]) == []
      assert MqttLens.Authz.roles_for_groups(roles, ["/mqtt-lens/dev"]) == ["dev-read"]
    end
  end

  describe "prod runtime.exs" do
    test "puts the role list in :mqtt_lens, :roles", %{tmp_dir: dir} do
      path = write_toml(dir, @prod_base_toml <> "\n" <> @two_roles)
      config = read_prod_runtime(path, write_secrets(dir))
      roles = config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:roles)
      assert [%Role{name: "dev-read"}, %Role{name: "ops-read-all"}] = roles
    end

    test "with no roles the list is empty", %{tmp_dir: dir} do
      path = write_toml(dir, @prod_base_toml)
      config = read_prod_runtime(path, write_secrets(dir))
      assert config |> Keyword.fetch!(:mqtt_lens) |> Keyword.fetch!(:roles) == []
    end

    test "a bad role stops startup with Config.Error", %{tmp_dir: dir} do
      path = write_toml(dir, @prod_base_toml <> "\n" <> role_toml(%{"deny" => ~s(["a/#/b"])}))
      assert_raise Config.Error, fn -> read_prod_runtime(path, write_secrets(dir)) end
    end

    test "a publish key stops startup with Config.Error", %{tmp_dir: dir} do
      path = write_toml(dir, @prod_base_toml <> "\n" <> role_toml(%{"publish" => ~s(["x/y"])}))
      assert_raise Config.Error, fn -> read_prod_runtime(path, write_secrets(dir)) end
    end
  end
end
