defmodule MqttLens.ConfigPublishStopTest do
  @moduledoc """
  The stop of sending (ml-orl.3, criterion 3) and the example files (P2.6).

  Spec: features/publish.md, P2.2, P2.6 and P2.7. Until the last task of the feature,
  `publish.enabled = true` stops each start, and no setting and no environment variable
  changes this.

  Contract under test:

    * `MqttLens.Config.Publish.load!/2` always raises for `enabled = true`, also in a test
      build. One of the error lines has the text `publish.enabled = true is not available`.
      `scripts/ci/image-check.sh` looks for the same text.
    * `MqttLens.Config.Publish.load_past_stop!/2` is the one way past the stop. The module has
      it only when `:publish_past_stop` of `:mqtt_lens` is `true` at compile time.
      `config/test.exs` sets this value, and no other config file does.
    * The start of the application is a second check. In a build that is not a test build,
      `MqttLens.Application.start/2` raises the same error when the app env has a `:publish`
      map with `enabled: true`. Reason: a flag of the VM (`-mqtt_lens publish ...` in the
      environment variable `ERL_FLAGS`) replaces the value of `config/runtime.exs`, with no
      loader.

  A new VM compiles the config modules again with the config of `:prod`, `:dev` and `:test`.
  Thus the tests see the code of a release, not the code of this test build.
  `MqttLens.Image.PublishStopTest` has the same check for the real image.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublishSettings, only: [settings: 2, write_secrets!: 2, put: 4, to_toml: 1]

  alias Config.Reader, as: ConfigReader
  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Config
  alias MqttLens.Config.Publish
  alias MqttLens.Config.Startup

  @moduletag :tmp_dir

  @root Path.expand("../..", __DIR__)
  @stop "publish.enabled = true is not available"

  # Names that a person could try. None of them is a setting of the app.
  @tries %{
    "MIX_ENV" => "test",
    "PUBLISH_PAST_STOP" => "true",
    "MQTT_LENS_PUBLISH_PAST_STOP" => "true",
    "MQTT_LENS_PUBLISH_ENABLED" => "true"
  }

  defp message(fun), do: Exception.message(assert_raise(Config.Error, fun))

  defp secrets_dir(dir, mode) do
    path = Path.join(dir, "#{mode}")
    File.mkdir!(path)
    write_secrets!(path, mode)
  end

  defp only_the_stop(message) do
    assert ["invalid configuration:", line] = String.split(message, "\n")
    assert line =~ @stop
  end

  # Reads prod runtime.exs as a release does, with the settings as a file.
  defp runtime(settings, dir) do
    file = Path.join(dir, "mqtt-lens.toml")
    File.write!(file, to_toml(settings))
    env = Map.merge(@tries, %{"MQTT_LENS_CONFIG" => file, "MQTT_LENS_SECRETS_DIR" => dir})
    saved = Map.new(env, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(env)

    try do
      ConfigReader.read!(Path.join(@root, "config/runtime.exs"), env: :prod, target: :host)
    after
      System.put_env(saved)
    end
  end

  describe "this test build" do
    test "load!/2 stops each valid configuration", %{tmp_dir: dir} do
      for mode <- [:option_a, :option_b] do
        secrets = secrets_dir(dir, mode)
        config = settings(mode, secrets)

        assert %{enabled: true} = Publish.load_past_stop!(config, secrets)
        only_the_stop(message(fn -> Publish.load!(config, secrets) end))
        only_the_stop(message(fn -> Startup.load!(config, secrets) end))
      end
    end

    test "config/runtime.exs stops, also with other environment variables", %{tmp_dir: dir} do
      for mode <- [:option_a, :option_b] do
        secrets = secrets_dir(dir, mode)
        only_the_stop(message(fn -> runtime(settings(mode, secrets), secrets) end))
      end
    end

    test "the stop does not hide other errors of the start", %{tmp_dir: dir} do
      secrets = secrets_dir(dir, :option_b)

      config =
        :option_b
        |> settings(secrets)
        |> put("publish", "send_window_minutes", 0)
        |> put("broker", "port", 0)

      message = message(fn -> Startup.load!(config, secrets) end)

      for text <- [@stop, "publish.send_window_minutes", "broker.port"],
          do: assert(message =~ text)
    end

    test "config/runtime.exs starts with enabled = false, and no user can send",
         %{tmp_dir: dir} do
      secrets = secrets_dir(dir, :option_b)
      config = :option_b |> settings(secrets) |> put("publish", "enabled", false)
      app_env = runtime(config, secrets)[:mqtt_lens]

      assert %{enabled: false} = app_env[:publish]
      scope = PublishScope.compile(app_env[:roles], ["/lab-testers"])
      assert PublishScope.permits?(scope, "lab/test/a/set") == false
      assert Authz.visible?(Authz.compile(app_env[:roles], ["/lab-testers"]), "lab/test/a/set")
    end

    # Thus the app env always has a value of the loader.
    test "config/runtime.exs sets :publish also with no [publish] table", %{tmp_dir: dir} do
      secrets = secrets_dir(dir, :option_a)
      config = :option_a |> settings(secrets) |> Map.drop(["publish", "roles"])
      assert %{enabled: false} = runtime(config, secrets)[:mqtt_lens][:publish]
    end
  end

  # Compiles the config modules and the application module again, with the config of one env.
  # It writes a map with the results.
  @script ~S"""
  [root, dir, env] = System.argv()
  env = String.to_atom(env)
  Mix.start()
  Mix.env(env)
  :ok = Application.load(:mqtt_lens)

  config = Config.Reader.read!(Path.join(root, "config/config.exs"), env: env, target: :host)
  Application.put_all_env(config)
  Code.compiler_options(ignore_module_conflict: true)

  files = ["config.ex", "application.ex" | Path.wildcard(Path.join(root, "lib/mqtt_lens/config/*.ex"))]
  files = Enum.map(files, &Path.expand(&1, Path.join(root, "lib/mqtt_lens")))
  beams = Path.join(dir, "beams")
  File.mkdir_p!(beams)

  {:ok, _, _} = Kernel.ParallelCompiler.compile_to_path(files, beams, return_diagnostics: true)

  publish = Path.join(beams, "Elixir.MqttLens.Config.Publish.beam")
  {:ok, {_, [imports: imports]}} = :beam_lib.chunks(String.to_charlist(publish), [:imports])

  outcome = fn fun ->
    try do
      {:returned, inspect(fun.())}
    rescue
      error -> {:raised, error.__struct__, Exception.message(error)}
    catch
      kind, reason -> {kind, inspect(reason)}
    end
  end

  settings = MqttLens.PublishSettings.settings(:option_a, dir)

  load = fn ->
    [
      outcome.(fn -> MqttLens.Config.Publish.load!(settings, dir) end),
      outcome.(fn -> MqttLens.Config.Startup.load!(settings, dir) end)
    ]
  end

  first = load.()

  # The value is not read again at run time.
  Application.put_env(:mqtt_lens, :publish_past_stop, true)
  second = load.()

  start =
    if env != :test do
      Process.flag(:trap_exit, true)
      Application.put_env(:mqtt_lens, :publish, %{enabled: true, anonymous: true})
      outcome.(fn -> MqttLens.Application.start(:normal, []) end)
    end

  result = %{
    exported: function_exported?(MqttLens.Config.Publish, :load_past_stop!, 2),
    imports: imports,
    loads: first ++ second,
    start: start
  }

  File.write!(Path.join(dir, "result"), :erlang.term_to_binary(result))
  """

  defp build(dir, env) do
    path = Path.join(dir, "#{env}")
    File.mkdir!(path)
    write_secrets!(path, :option_a)
    script = Path.join(path, "script.exs")
    File.write!(script, @script)
    ebin = Path.join([Mix.Project.build_path(), "lib", "*", "ebin"])

    {out, status} =
      System.cmd(
        System.find_executable("elixir"),
        ["-pa", ebin, script, @root, path, "#{env}"],
        cd: path,
        env: Map.to_list(Map.put(@tries, "ELIXIR_ERL_OPTIONS", nil)),
        stderr_to_stdout: true
      )

    assert status == 0, "the #{env} build failed:\n" <> String.slice(out, 0, 3_000)
    path |> Path.join("result") |> File.read!() |> :erlang.binary_to_term()
  end

  describe "a build that is not a test build" do
    test "has no way past the stop", %{tmp_dir: dir} do
      # The test build shows that this test sees the way past the stop when it is there.
      assert build(dir, :test).exported

      for env <- [:prod, :dev] do
        result = build(dir, env)
        refute result.exported, "a #{env} build has load_past_stop!/2"

        assert [_, _, _, _] = result.loads

        for load <- result.loads do
          assert {:raised, Config.Error, message} = load
          only_the_stop(message)
        end

        assert {:raised, Config.Error, message} = result.start
        assert message =~ @stop

        # The loader reads no value of the environment or of the app env at run time.
        for {module, function, arity} <- result.imports do
          refute {module, function} in [
                   {System, :get_env},
                   {System, :fetch_env},
                   {System, :fetch_env!},
                   {:os, :getenv},
                   {:os, :env},
                   {Application, :get_env},
                   {Application, :fetch_env},
                   {Application, :fetch_env!},
                   {Application, :get_all_env},
                   {:application, :get_env},
                   {:application, :get_all_env},
                   {:persistent_term, :get},
                   {:init, :get_argument},
                   {:init, :get_plain_arguments}
                 ],
                 "Config.Publish calls #{inspect(module)}.#{function}/#{arity}"
        end
      end
    end

    test "only config/test.exs sets the value, and only Config.Publish uses it" do
      for {env, expected} <- [prod: nil, dev: nil, test: true] do
        config =
          ConfigReader.read!(Path.join(@root, "config/config.exs"), env: env, target: :host)

        assert config[:mqtt_lens][:publish_past_stop] == expected, "#{env}"
      end

      for {text, files} <- [
            {"publish_past_stop", ["config/test.exs", "lib/mqtt_lens/config/publish.ex"]},
            {"load_past_stop!", ["lib/mqtt_lens/config/publish.ex"]}
          ] do
        found =
          for file <- Path.wildcard(Path.join(@root, "{config,lib,rel}/**/*.*")),
              File.regular?(file),
              File.read!(file) =~ text,
              do: Path.relative_to(file, @root)

        assert Enum.sort(found) == files, text
      end
    end
  end

  # --- P2.6 ---------------------------------------------------------------------------------

  describe "P2.6: no default config and no example file turns sending on" do
    # True when a `[publish]` table of the text has `enabled = true`. Spaces at the start are
    # permitted, because a YAML file can hold the text of the settings.
    defp sending_on?(text), do: sending_on?(String.split(text, "\n"), nil)

    defp sending_on?([], _section), do: false

    defp sending_on?([line | rest], section) do
      case Regex.run(~r/^\s*\[+([\w-]+)\]+\s*(?:#.*)?$/, line) do
        [_, name] -> sending_on?(rest, name)
        nil -> (section == "publish" and on_line?(line)) or sending_on?(rest, section)
      end
    end

    defp on_line?(line), do: line =~ ~r/^\s*enabled\s*=\s*true\b/

    test "the check finds a file that does" do
      assert sending_on?(
               ~s([broker]\nhost = "a"\n  [publish] # x\n  a = ["b"]\n  enabled = true\n)
             )

      refute sending_on?("[publish]\nenabled = false\n[other]\nenabled = true\n")
    end

    test "the files of the repository" do
      files =
        for pattern <- ["{config,deploy,rel,e2e}/**/*", "test/support/**/*", "*.{toml,yml,yaml}"],
            file <- Path.wildcard(Path.join(@root, pattern)),
            not String.contains?(file, "/node_modules/"),
            File.regular?(file),
            do: file

      assert Path.join(@root, "test/support/image/mqtt-lens.toml") in files
      assert Path.join(@root, "deploy/helm/mqtt-lens/values.yaml") in files
      for file <- files, do: refute(sending_on?(File.read!(file)), file)

      for env <- [:prod, :dev, :test] do
        config =
          ConfigReader.read!(Path.join(@root, "config/config.exs"), env: env, target: :host)

        refute match?(%{enabled: true}, config[:mqtt_lens][:publish]), "#{env}"
      end
    end
  end
end
