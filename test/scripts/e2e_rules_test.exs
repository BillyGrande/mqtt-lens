defmodule MqttLens.E2eRulesTest do
  # Supply chain rules of the browser test (ml-dek.8, criteria 5 and 6).
  # Spec: architecture/supply-chain.md, "Browser test dependencies".
  # This file uses no Docker, no network and no Node.
  #
  # Contract of scripts/ci/e2e.sh:
  #   scripts/ci/e2e.sh --check-rules DIR
  #     Runs only the rule check on the folder DIR (package.json, package-lock.json and
  #     playwright.config.ts) and stops. It does not call npm, npx, node, docker, mix or
  #     curl (jq is permitted). Exit 0 when DIR obeys the rules. If not, exit not 0, and
  #     the output names the package or the file that is wrong.
  #     Rules:
  #       - each version in dependencies, devDependencies and optionalDependencies of
  #         package.json is exact (1.2.3 or 1.2.3-beta.1; no range, tag, URL or alias);
  #       - @playwright/test is one of them;
  #       - package-lock.json has the same versions, in packages[""] and in
  #         packages["node_modules/<name>"].version;
  #       - each package in package-lock.json has an integrity hash;
  #       - playwright.config.ts names no firefox and no webkit.
  #   scripts/ci/e2e.sh
  #     Runs the same check on e2e/ of the current repository BEFORE it calls npm, npx,
  #     node, docker, mix or curl. Then it runs the browser test.
  #   The install commands are literal text in the script ("npm ci ... --ignore-scripts",
  #   "playwright install chromium"), so that this test can read them.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "scripts/ci/e2e.sh")
  @workflow Path.join(@root, ".github/workflows/e2e.yml")
  @e2e Path.join(@root, "e2e")

  @exact ~r/\A\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?\z/
  @groups ["dependencies", "devDependencies", "optionalDependencies"]
  @external ["npm", "npx", "node", "docker", "mix", "curl"]
  @version "1.66.1"
  @integrity "sha512-" <> String.duplicate("A", 86) <> "=="

  @clean_env [
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_DIR", nil},
    {"GIT_WORK_TREE", nil},
    {"GIT_INDEX_FILE", nil},
    {"MAKEFLAGS", nil},
    {"MFLAGS", nil},
    {"MAKELEVEL", nil}
  ]

  setup do
    dir = Path.join(System.tmp_dir!(), "e2e-rules-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "bin"))
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  # --- fixtures ------------------------------------------------------------------

  defp good_package do
    %{
      "name" => "e2e-fixture",
      "private" => true,
      "devDependencies" => %{"@playwright/test" => @version}
    }
  end

  # The engines and dependencies fields of a locked package can have ranges. They are
  # not a version of our package.json, so the check must accept them.
  defp good_lock do
    %{
      "name" => "e2e-fixture",
      "lockfileVersion" => 3,
      "requires" => true,
      "packages" => %{
        "" => %{
          "name" => "e2e-fixture",
          "devDependencies" => %{"@playwright/test" => @version}
        },
        "node_modules/@playwright/test" =>
          locked("@playwright/test", %{"dependencies" => %{"playwright" => @version}}),
        "node_modules/playwright" =>
          locked("playwright", %{"dependencies" => %{"playwright-core" => "^" <> @version}}),
        "node_modules/playwright-core" => locked("playwright-core", %{})
      }
    }
  end

  defp locked(name, extra) do
    base = Path.basename(name)

    Map.merge(
      %{
        "version" => @version,
        "resolved" => "https://registry.npmjs.org/#{name}/-/#{base}-#{@version}.tgz",
        "integrity" => @integrity,
        "dev" => true,
        "engines" => %{"node" => ">=18"}
      },
      extra
    )
  end

  defp good_config do
    """
    import { defineConfig } from "@playwright/test";
    export default defineConfig({
      projects: [{ name: "chromium", use: { browserName: "chromium" } }],
    });
    """
  end

  # The package.json and the lock file have the same spec for @playwright/test.
  defp with_spec(spec, group \\ "devDependencies") do
    deps = %{group => %{"@playwright/test" => spec}}
    package = good_package() |> Map.delete("devDependencies") |> Map.merge(deps)

    lock =
      update_in(good_lock(), ["packages", ""], fn root ->
        root |> Map.delete("devDependencies") |> Map.merge(deps)
      end)

    {package, lock}
  end

  defp write_e2e(dir, package, lock, config \\ good_config()) do
    e2e = Path.join(dir, "e2e")
    File.mkdir_p!(e2e)
    File.write!(Path.join(e2e, "package.json"), JSON.encode!(package))
    File.write!(Path.join(e2e, "package-lock.json"), JSON.encode!(lock))
    File.write!(Path.join(e2e, "playwright.config.ts"), config)
    e2e
  end

  # --- run of the script with fake external commands -------------------------------

  # Each fake command writes its name to a log file and fails with 99.
  defp run(dir, script, args, cwd) do
    log = Path.join(dir, "calls.log")
    File.write!(log, "")
    bin = Path.join(dir, "bin")

    for name <- @external do
      fake = Path.join(bin, name)
      File.write!(fake, "#!/bin/sh\necho \"#{name} $*\" >> '#{log}'\nexit 99\n")
      File.chmod!(fake, 0o755)
    end

    env = [{"PATH", bin <> ":" <> System.get_env("PATH", "")} | @clean_env]

    {out, code} =
      System.cmd("timeout", ["30", script | args], cd: cwd, env: env, stderr_to_stdout: true)

    {out, code, File.read!(log)}
  end

  defp check_rules(dir, e2e) do
    assert File.regular?(@script), "scripts/ci/e2e.sh does not exist"
    {out, code, log} = run(dir, @script, ["--check-rules", e2e], @root)
    assert log == "", "--check-rules called an external command: #{log}"
    {out, code}
  end

  defp assert_refused(dir, e2e, name) do
    # The good fixture passes, so the failure comes from the bad value.
    good = write_e2e(Path.join(dir, "good"), good_package(), good_lock())
    assert {_out, 0} = check_rules(dir, good)

    {out, code} = check_rules(dir, e2e)
    assert code != 0, "the check accepted the bad fixture: #{out}"
    assert out =~ name, "the output does not name #{name}: #{out}"
  end

  # --- text helpers ----------------------------------------------------------------

  defp read!(path) do
    assert File.regular?(path), "#{Path.relative_to(path, @root)} does not exist"
    File.read!(path)
  end

  # The code of the script: no comment lines, no text of echo and printf, no
  # "command -v" and no word list of a for loop, and continuation lines joined.
  defp script_code do
    @script
    |> read!()
    |> String.replace(~r/\\\n\s*/, " ")
    |> String.replace(~r/^[ \t]*#.*$/m, "")
    |> String.replace(~r/\bcommand -v [^;&|)\n]*/, "")
    |> String.replace(~r/\bfor \w+ in [^;\n]*/, "")
    |> String.replace(~r/\b(echo|printf)\s+("[^"\n]*"|'[^'\n]*')/, "")
  end

  defp workflow do
    @workflow
    |> read!()
    |> String.replace(~r/^[ \t]*#.*$/m, "")
    |> String.replace(~r/[ \t]+#.*$/m, "")
  end

  defp make_n(target) do
    System.cmd("make", ["-n", target], cd: @root, env: @clean_env, stderr_to_stdout: true)
  end

  defp json!(name), do: @e2e |> Path.join(name) |> read!() |> JSON.decode!()

  defp specs(map), do: Enum.reduce(@groups, %{}, &Map.merge(&2, Map.get(map, &1, %{})))

  # --- e2e/package.json and e2e/package-lock.json ------------------------------------

  describe "the files in e2e/" do
    test "package.json has only exact versions, and @playwright/test is one of them" do
      specs = specs(json!("package.json"))
      assert Map.has_key?(specs, "@playwright/test")

      for {name, spec} <- specs do
        assert spec =~ @exact, "#{name} has no exact version: #{inspect(spec)}"
      end
    end

    test "package-lock.json has the same versions as package.json" do
      package = json!("package.json")
      packages = json!("package-lock.json")["packages"]

      assert specs(packages[""]) == specs(package)

      for {name, spec} <- specs(package) do
        assert packages["node_modules/#{name}"]["version"] == spec
      end
    end

    test "each package in package-lock.json has an exact version and a sha512 hash" do
      packages = Map.delete(json!("package-lock.json")["packages"], "")
      assert packages != %{}

      for {path, entry} <- packages do
        assert entry["version"] =~ @exact, "#{path} has no exact version"
        assert entry["integrity"] =~ ~r/\Asha512-\S+\z/, "#{path} has no sha512 integrity hash"

        assert String.starts_with?(entry["resolved"] || "", "https://registry.npmjs.org/"),
               "#{path} does not come from the npm registry"
      end
    end

    test "the Playwright config names no other browser than Chromium" do
      refute read!(Path.join(@e2e, "playwright.config.ts")) =~ ~r/firefox|webkit/i
    end

    test "the rule check of e2e.sh accepts them", %{dir: dir} do
      assert File.dir?(@e2e), "e2e/ does not exist"
      {out, code} = check_rules(dir, @e2e)
      assert code == 0, out
    end
  end

  # --- e2e.sh --check-rules ------------------------------------------------------------

  describe "e2e.sh --check-rules" do
    test "the script is executable" do
      assert File.regular?(@script), "scripts/ci/e2e.sh does not exist"
      assert Bitwise.band(File.stat!(@script).mode, 0o111) != 0
    end

    test "accepts exact versions with a lock file that agrees", %{dir: dir} do
      {out, code} = check_rules(dir, write_e2e(dir, good_package(), good_lock()))
      assert code == 0, out
    end

    for spec <- [
          "^1.66.1",
          "~1.66.1",
          ">=1.66.1",
          "<2.0.0",
          "1.66.x",
          "1.66",
          "1",
          "*",
          "",
          "latest",
          "1.66.0 || 1.66.1",
          "1.66.0 - 1.66.1",
          "npm:@playwright/test@^1.66.1",
          "git+https://example.invalid/playwright.git",
          "https://example.invalid/playwright-1.66.1.tgz",
          "file:../playwright"
        ] do
      test "refuses the version #{inspect(spec)}", %{dir: dir} do
        {package, lock} = with_spec(unquote(spec))
        assert_refused(dir, write_e2e(dir, package, lock), "@playwright/test")
      end
    end

    for group <- @groups do
      test "refuses a range in #{group}", %{dir: dir} do
        {package, lock} = with_spec("^1.66.1", unquote(group))
        assert_refused(dir, write_e2e(dir, package, lock), "@playwright/test")
      end
    end

    test "refuses a range in a second package when @playwright/test is exact", %{dir: dir} do
      dep = &put_in(&1, ["devDependencies", "typescript"], "^" <> @version)
      package = dep.(good_package())

      lock =
        good_lock()
        |> update_in(["packages", ""], dep)
        |> put_in(["packages", "node_modules/typescript"], locked("typescript", %{}))

      assert_refused(dir, write_e2e(dir, package, lock), "typescript")
    end

    test "refuses a package.json with no @playwright/test", %{dir: dir} do
      package = Map.put(good_package(), "devDependencies", %{})
      lock = put_in(good_lock(), ["packages", "", "devDependencies"], %{})
      assert_refused(dir, write_e2e(dir, package, lock), "@playwright/test")
    end

    test "refuses a lock file whose root spec is not the package.json version", %{dir: dir} do
      path = ["packages", "", "devDependencies", "@playwright/test"]
      lock = put_in(good_lock(), path, "1.66.0")
      assert_refused(dir, write_e2e(dir, good_package(), lock), "@playwright/test")
    end

    test "refuses a lock file with another installed version", %{dir: dir} do
      path = ["packages", "node_modules/@playwright/test", "version"]
      lock = put_in(good_lock(), path, "1.66.0")
      assert_refused(dir, write_e2e(dir, good_package(), lock), "@playwright/test")
    end

    test "refuses a lock file without the entry of a dependency", %{dir: dir} do
      {_, lock} = pop_in(good_lock(), ["packages", "node_modules/@playwright/test"])
      assert_refused(dir, write_e2e(dir, good_package(), lock), "@playwright/test")
    end

    test "refuses a transitive package with no integrity hash", %{dir: dir} do
      {_, lock} = pop_in(good_lock(), ["packages", "node_modules/playwright-core", "integrity"])
      assert_refused(dir, write_e2e(dir, good_package(), lock), "playwright-core")
    end

    test "refuses a transitive package with an empty integrity hash", %{dir: dir} do
      path = ["packages", "node_modules/playwright-core", "integrity"]
      lock = put_in(good_lock(), path, "")
      assert_refused(dir, write_e2e(dir, good_package(), lock), "playwright-core")
    end

    test "refuses a lock file with no packages map", %{dir: dir} do
      lock = Map.delete(good_lock(), "packages")
      assert_refused(dir, write_e2e(dir, good_package(), lock), "package-lock.json")
    end

    for file <- ["package.json", "package-lock.json"] do
      test "refuses a folder with no #{file}", %{dir: dir} do
        e2e = write_e2e(dir, good_package(), good_lock())
        File.rm!(Path.join(e2e, unquote(file)))
        assert_refused(dir, e2e, unquote(file))
      end

      test "refuses a #{file} that is not JSON", %{dir: dir} do
        e2e = write_e2e(dir, good_package(), good_lock())
        File.write!(Path.join(e2e, unquote(file)), "{ not json")
        assert_refused(dir, e2e, unquote(file))
      end
    end

    for browser <- ["firefox", "webkit"] do
      test "refuses a Playwright config with #{browser}", %{dir: dir} do
        config = String.replace(good_config(), "chromium", unquote(browser))
        e2e = write_e2e(dir, good_package(), good_lock(), config)
        assert_refused(dir, e2e, "playwright.config.ts")
      end
    end
  end

  # --- the full run of e2e.sh ------------------------------------------------------------

  describe "e2e.sh in a temporary repository" do
    # The script is a copy, so that it finds the e2e/ folder of the temporary repository.
    setup %{dir: dir} do
      assert File.regular?(@script), "scripts/ci/e2e.sh does not exist"
      repo = Path.join(dir, "repo")
      copy = Path.join(repo, "scripts/ci/e2e.sh")
      File.mkdir_p!(Path.dirname(copy))
      File.cp!(@script, copy)
      File.chmod!(copy, 0o755)
      {_, 0} = System.cmd("git", ["init", "-q", repo], env: @clean_env, stderr_to_stdout: true)
      {:ok, repo: repo, copy: copy}
    end

    test "stops on a version range before it calls an external command",
         %{dir: dir, repo: repo, copy: copy} do
      {package, lock} = with_spec("^1.66.1")
      write_e2e(repo, package, lock)

      {out, code, log} = run(dir, copy, [], repo)
      assert code != 0
      assert out =~ "@playwright/test"
      assert log == "", "e2e.sh called a command before the rule check failed: #{log}"
    end

    test "continues after the rule check when the files are good",
         %{dir: dir, repo: repo, copy: copy} do
      write_e2e(repo, good_package(), good_lock())

      {out, _code, log} = run(dir, copy, [], repo)
      assert log != "", "e2e.sh called no external command with good files: #{out}"
    end
  end

  describe "the install commands of e2e.sh" do
    test "npm runs only as npm ci --ignore-scripts" do
      calls =
        ~r/(?:^|[\s;&|(])npm\s+([^;&|)\n]*)/m
        |> Regex.scan(script_code(), capture: :all_but_first)
        |> List.flatten()

      assert calls != [], "e2e.sh has no npm ci command"

      for args <- calls do
        words = args |> String.replace(~r/--prefix[ =]\S+/, "") |> String.split()

        assert Enum.find(words, &(not String.starts_with?(&1, "-"))) == "ci",
               "npm runs with another command than ci: npm #{args}"

        assert "--ignore-scripts" in words, "no --ignore-scripts: npm #{args}"
      end
    end

    test "no other package manager runs" do
      refute script_code() =~ ~r/(^|[\s;&|(])(yarn|pnpm|bun|bunx|corepack)\s/m
    end

    test "playwright installs only chromium" do
      calls =
        ~r/playwright["']?\s+install\b([^;&|)\n]*)/
        |> Regex.scan(script_code(), capture: :all_but_first)
        |> List.flatten()

      assert calls != [], "e2e.sh has no playwright install command"

      for args <- calls do
        browsers =
          args
          |> String.replace(~r/\d?>\S*/, "")
          |> String.split()
          |> Enum.reject(&String.starts_with?(&1, "-"))

        assert browsers == ["chromium"], "not only chromium: playwright install#{args}"
      end
    end
  end

  # --- .github/workflows/e2e.yml -----------------------------------------------------------

  describe "the workflow e2e.yml" do
    test "runs make e2e on each pull request" do
      yml = workflow()

      # "pull_request:" with no value and no nested filter (branches, paths, types).
      assert yml =~ ~r/^on:\s*\n(?:[ ]+.*\n|\s*\n)*?  pull_request:[ ]*\n(?![ ]{3,}\S)/m
      refute yml =~ "pull_request_target"
      refute yml =~ "workflow_run"
      assert yml =~ ~r/\bmake e2e\b/
      refute yml =~ ~r/continue-on-error:\s*true/
    end

    test "has the permission contents: read and no other permission" do
      yml = workflow()
      assert yml =~ ~r/^permissions:[ ]*\n  contents: read[ ]*\n(?![ ]+\S)/m

      # A job must not set its own permissions.
      assert length(Regex.scan(~r/^\s*permissions:/m, yml)) == 1
    end

    test "uses no secrets" do
      refute workflow() =~ ~r/\bsecrets\b/i
    end

    test "pins each action by commit SHA" do
      uses = Regex.scan(~r/\buses:\s*(\S+)/, workflow(), capture: :all_but_first)
      assert uses != []

      for [action] <- uses do
        assert action =~ ~r/\A[\w.-]+\/[\w.\/-]+@[0-9a-f]{40}\z/, "no commit SHA: #{action}"
      end
    end

    test "pins an exact Node version" do
      yml = workflow()
      assert yml =~ "actions/setup-node@"

      versions = Regex.scan(~r/\bnode-version:\s*(\S+)/, yml, capture: :all_but_first)
      assert versions != [], "e2e.yml has no node-version"

      for [version] <- versions do
        assert String.replace(version, ["\"", "'"], "") =~ ~r/\A\d+\.\d+\.\d+\z/,
               "the Node version is not exact: #{version}"
      end
    end
  end

  # --- Makefile --------------------------------------------------------------------------------

  describe "the Makefile" do
    test "make e2e runs scripts/ci/e2e.sh" do
      {out, code} = make_n("e2e")
      assert code == 0, out
      assert out =~ ~r{^(bash )?scripts/ci/e2e\.sh\s*$}m

      # A folder with the name e2e exists, so the target must be phony.
      assert File.read!(Path.join(@root, "Makefile")) =~ ~r/^\.PHONY:.*\be2e\b/m
    end

    test "make check does not run the browser test" do
      {out, code} = make_n("check")
      assert code == 0, out
      assert out =~ "mix test"
      refute out =~ ~r/e2e|playwright|npm/
    end
  end
end
