defmodule MqttLens.KindRulesTest do
  # Rules of the install test on a kind cluster (ml-627.3, criteria 1, 5, 6 and 7).
  # Specs: architecture/deployment.md, architecture/testing.md.
  # This file uses no Docker, no network and no cluster. scripts/ci/kind.sh runs here only
  # with fake commands, a temporary HOME and a temporary copy of the repository.
  # The checks that need a cluster (criteria 2 to 5) are steps of scripts/ci/kind.sh.
  #
  # Contract of scripts/ci/kind.sh (no arguments; `make kind` runs it):
  #   kind binary
  #     - The script downloads kind with curl ("-o FILE" or stdout) from a URL that has an
  #       exact version (vX.Y.Z) and the file name kind-linux-<arch> (or kind-darwin-<arch>).
  #     - The SHA-256 is literal text in the script, in a variable with a name that starts
  #       with kind_sha256: kind_sha256_amd64="<64 hex>" (upper case is also correct).
  #     - The script checks the sum before it runs the file. It never runs another kind.
  #   kubeconfig
  #     - One file in a temporary folder. Each kubectl and helm command, and each kind
  #       "create cluster", "delete cluster" and "export kubeconfig", has the option
  #       --kubeconfig with this file. In the text of the script, --kubeconfig comes directly
  #       after the word kubectl or helm. A wrapper function has another name (k, h).
  #     - The script never uses ~/.kube or the KUBECONFIG of the caller.
  #   cluster
  #     - "kind create cluster --name N". Each other kind command for a cluster has --name N.
  #     - At the end, also after an error, "kind delete cluster --name N" runs one time.
  #       It runs only if "create" was successful: after a failed "create", the name can
  #       belong to a cluster of someone else (kind removes its own nodes after an error).
  #   end
  #     - The script removes its temporary files and changes no file in the repository.
  #     - If a check has no proof, the script fails. Fake commands that always exit 0 and
  #       print nothing must not give a pass.
  #     - Each wait loop counts its attempts and calls sleep. It does not read the clock.
  #   images
  #     - Each image has name@sha256:<64 hex>: the node image, "image:" in deploy/kind,
  #       "docker pull" and --image. A variable for --image or "docker pull" has a literal
  #       value of this form in the script.
  #       Only the local image of the app has a digest that is known at run time.
  #   secrets
  #     - The script makes the demo secrets at run time (openssl rand or /dev/urandom).
  #       deploy/kind has only placeholders: ${NAME}, @NAME@ or __NAME__.
  #   push
  #     - The script pushes nothing, to no registry, and it does no login to a registry.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "scripts/ci/kind.sh")
  @workflow Path.join(@root, ".github/workflows/kind.yml")
  @manifests Path.join(@root, "deploy/kind")

  @pinned ~r/\A[a-z0-9][\w.\/:-]*@sha256:[0-9a-f]{64}\z/
  @kind_pin ~r/(\bkind_sha256\w*=["']?)[0-9a-f]{64}\b/i
  @fake_digest "sha256:" <> String.duplicate("a", 64)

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

  # --- text helpers ----------------------------------------------------------------

  defp read!(path) do
    assert File.regular?(path), "#{Path.relative_to(path, @root)} does not exist"
    File.read!(path)
  end

  # The code of a shell script: no comment lines, no text of messages, no "command -v" and
  # no word list of a for loop, and continuation lines joined. A message with a command
  # substitution stays, because it has code.
  defp shell_code(text) do
    text =
      text
      |> String.replace(~r/\\\n\s*/, " ")
      |> String.replace(~r/^[ \t]*#.*$/m, "")
      |> String.replace(~r/\bcommand -v [^;&|)\n]*/, "")
      |> String.replace(~r/\bfor \w+ in [^;\n]*/, "")

    message = ~r/\b(echo|printf|fail|die|log|info|warn|note|step)\s+("[^"\n]*"|'[^'\n]*')/

    Regex.replace(message, text, fn all, _command, _string ->
      if all =~ ~r/\$\(|`/, do: all, else: ""
    end)
  end

  defp script_code, do: @script |> read!() |> shell_code()

  defp yaml_code(text) do
    text
    |> String.replace(~r/^[ \t]*#.*$/m, "")
    |> String.replace(~r/[ \t]+#.*$/m, "")
  end

  defp workflow, do: @workflow |> read!() |> yaml_code()

  # All files of deploy/kind as {relative path, text}.
  defp manifests do
    files = @manifests |> Path.join("**") |> Path.wildcard(match_dot: true)
    files = Enum.filter(files, &File.regular?/1)
    assert files != [], "deploy/kind has no files"
    Enum.map(files, &{Path.relative_to(&1, @root), File.read!(&1)})
  end

  defp shell_files do
    scripts = for {path, text} <- manifests(), String.ends_with?(path, ".sh"), do: {path, text}
    [{"scripts/ci/kind.sh", read!(@script)} | scripts]
  end

  defp unquoted(value), do: String.replace(value, ["\"", "'"], "")

  defp make_n(target) do
    System.cmd("make", ["-n", target], cd: @root, env: @clean_env, stderr_to_stdout: true)
  end

  # --- detectors ---------------------------------------------------------------------

  # The kubectl and helm commands in the text that do not have --kubeconfig as first word.
  defp commands_without_kubeconfig(code) do
    ~r/(?:^|[\s;&|(`!])((?:kubectl|helm)[ \t]+(?:[-$"']|(?:annotate|apply|auth|cluster-info|config|cp|create|debug|delete|describe|exec|expose|get|history|install|label|lint|list|logs|patch|port-forward|replace|rollback|rollout|run|scale|set|status|template|uninstall|upgrade|wait)\b)[^\n]*)/m
    |> Regex.scan(code, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reject(&(&1 =~ ~r/\A(kubectl|helm)[ \t]+--kubeconfig[= ]/))
  end

  # The literal values that look like a secret: "password: abc", "FOO_SECRET=abc", a
  # Keycloak credential, or an env entry with the name ..._PASSWORD and a value.
  defp literal_secrets(text) do
    word = "(?:password|passwd|secret|salt|secret_key_base|private_key|cookie|token)"

    pairs =
      Regex.scan(
        ~r/(?<![\w.$-])["']?([\w.-]*#{word})["']?[ \t]*[:=][ \t]*(["']?[^\s,}\]]+)/i,
        text,
        capture: :all_but_first
      )

    entries =
      Regex.scan(
        ~r/["']?(?:name|type)["']?:[ \t]*["']?([\w.-]*#{word})["']?[ \t]*,?\s*["']?value["']?:[ \t]*(["']?[^\s,}\]]+)/i,
        text,
        capture: :all_but_first
      )

    for [key, value] <- pairs ++ entries,
        # Names of a Kubernetes Secret and switches are not secret values.
        key not in ["existingSecret", "automountServiceAccountToken"],
        value = unquoted(value),
        value != "",
        value not in ["true", "false", "|", "|-", ">", ">-", "{", "["],
        not (value =~ ~r/\A(\$|@\w+@|__\w+__|\/|<)/),
        do: "#{key}: #{value}"
  end

  # The secret values that are in the repository for the local environment.
  defp repo_secrets do
    realm = JSON.decode!(File.read!(Path.join(@root, "deploy/keycloak/realm-example.json")))
    clients = for %{"secret" => secret} <- realm["clients"], do: secret
    users = for user <- realm["users"], %{"value" => v} <- user["credentials"] || [], do: v

    files =
      for file <- Path.wildcard(Path.join(@root, "test/support/image/secrets/*")),
          do: String.trim(File.read!(file))

    broker =
      @root
      |> Path.join("deploy/emqx/users-bootstrap.csv")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.drop(1)
      |> Enum.map(&(&1 |> String.split(",") |> Enum.at(1)))

    secrets = Enum.uniq(clients ++ users ++ files ++ broker)
    assert length(secrets) > 5
    assert Enum.all?(secrets, &(is_binary(&1) and byte_size(&1) >= 8))
    secrets
  end

  # --- run of the script with fake commands --------------------------------------------

  # Each fake command writes one record to the log: name, KUBECONFIG and the arguments.
  # FAKE_FAIL names the command that fails.
  defp fake(log, name, body) do
    """
    #!/bin/sh
    rec="$(printf '%s\\037%s' '#{name}' "${KUBECONFIG-}"; for a in "$@"; do printf '\\037%s' "$a"; done)"
    printf '%s\\036' "$rec" >> '#{log}'
    [ "${FAKE_FAIL-}" != '#{name}' ] || { echo 'fake #{name}: error' >&2; exit 1; }
    #{body}
    """
  end

  # The kind that the fake curl gives. "create cluster" writes the kubeconfig file and keeps
  # a copy of the cluster config.
  defp kind_body(dir) do
    """
    sub="${1-} ${2-}"
    if [ "$sub" = "get clusters" ]; then echo other-cluster; exit 0; fi
    [ "$sub" = "create cluster" ] || exit 0
    config=; kubeconfig=; prev=
    for a in "$@"; do
      case "$prev" in --config) config="$a" ;; --kubeconfig) kubeconfig="$a" ;; esac
      case "$a" in --config=*) config="${a#*=}" ;; --kubeconfig=*) kubeconfig="${a#*=}" ;; esac
      prev="$a"
    done
    if [ "$config" = - ]; then cat > '#{dir}/kind-config.yaml'
    elif [ -n "$config" ]; then cat "$config" > '#{dir}/kind-config.yaml'; fi
    if [ "${FAKE_FAIL-}" = kind-create ]; then
      echo 'ERROR: node(s) already exist for a cluster with this name' >&2
      exit 1
    fi
    if [ -n "$kubeconfig" ]; then echo 'apiVersion: v1' > "$kubeconfig"; fi
    """
  end

  # Gives the fake kind for the kind URL. Each other URL gives an empty answer.
  defp curl_body(dir) do
    """
    out=; url=; prev=
    for a in "$@"; do
      case "$prev" in -o|--output|-[a-zA-Z]*o) out="$a"; prev=; continue ;; esac
      case "$a" in
        --output=*) out="${a#*=}" ;;
        http*kind-linux-*|http*kind-darwin-*) url="$a" ;;
      esac
      prev="$a"
    done
    [ -n "$url" ] || exit 0
    if [ -n "$out" ]; then cat '#{dir}/fake-kind' > "$out"; else cat '#{dir}/fake-kind'; fi
    """
  end

  # Keeps a copy of all files and of the stdin that kubectl gets. Words after "--" are a
  # command in a pod.
  defp kubectl_body(dir) do
    """
    prev=
    for a in "$@"; do
      [ "$a" != -- ] || break
      path="${a##*=}"
      if [ "$path" = - ]; then
        case "$prev$a" in -f-|--filename-|-f=-|--filename=-) cat >> '#{dir}/kubectl-input' ;; esac
      elif [ -f "$path" ]; then cat "$path" >> '#{dir}/kubectl-input'
      elif [ -d "$path" ]; then find "$path" -type f -exec cat {} + >> '#{dir}/kubectl-input'
      fi
      prev="$a"
    done
    """
  end

  defp write_exec!(path, text) do
    File.write!(path, text)
    File.chmod!(path, 0o755)
  end

  # A copy of the repository (also files that are not committed) with fake commands.
  defp sandbox(_context) do
    script = read!(@script)
    dir = Path.join(System.tmp_dir!(), "kind-rules-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    for name <- ["bin", "tmp", "home/.kube", "repo"], do: File.mkdir_p!(Path.join(dir, name))

    {files, 0} =
      System.cmd("git", ["ls-files", "-z", "-co", "--exclude-standard"],
        cd: @root,
        env: @clean_env
      )

    repo = Path.join(dir, "repo")

    for file <- String.split(files, <<0>>, trim: true),
        File.regular?(Path.join(@root, file)) do
      File.mkdir_p!(Path.dirname(Path.join(repo, file)))
      File.cp!(Path.join(@root, file), Path.join(repo, file))
    end

    {_, 0} = System.cmd("git", ["init", "-q", repo], env: @clean_env, stderr_to_stdout: true)

    decoy = "apiVersion: v1\nkind: Config\n# decoy: kind.sh must not touch this file\n"
    File.write!(Path.join(dir, "home/.kube/config"), decoy)
    File.write!(Path.join(dir, "caller-kubeconfig"), decoy)

    log = Path.join(dir, "calls.log")
    File.write!(log, "")
    write_exec!(Path.join(dir, "fake-kind"), fake(log, "kind", kind_body(dir)))

    bodies = %{
      "curl" => curl_body(dir),
      "kubectl" => kubectl_body(dir),
      "docker" => "echo '#{@fake_digest}'"
    }

    names = ~w(curl kubectl docker helm mix npm npx node sleep)
    refused = ~w(wget sudo podman nerdctl skopeo crane oras cosign gh az aws gcloud)
    for name <- names, do: fake_command(dir, log, name, Map.get(bodies, name, ""))
    for name <- refused, do: fake_command(dir, log, name, "exit 99")
    # A kind that is on the PATH of the machine: its version is not known.
    write_exec!(Path.join(dir, "bin/kind"), fake(log, "path-kind", kind_body(dir)))

    {:ok, dir: dir, repo: repo, script: script}
  end

  defp fake_command(dir, log, name, body),
    do: write_exec!(Path.join([dir, "bin", name]), fake(log, name, body))

  # The pin of the real kind becomes the sum of the fake kind, in the copy only.
  defp accept_fake_kind(%{dir: dir, repo: repo, script: script}) do
    assert script =~ @kind_pin, "kind.sh has no kind_sha256...=<64 hex>"
    sum = :sha256 |> :crypto.hash(File.read!(Path.join(dir, "fake-kind")))
    sum = Base.encode16(sum, case: :lower)
    copy = Path.join(repo, "scripts/ci/kind.sh")
    write_exec!(copy, Regex.replace(@kind_pin, script, "\\g{1}#{sum}"))
  end

  defp run(%{dir: dir, repo: repo}, fail) do
    env = [
      {"PATH", Path.join(dir, "bin") <> ":" <> System.get_env("PATH", "")},
      {"HOME", Path.join(dir, "home")},
      {"TMPDIR", Path.join(dir, "tmp")},
      {"KUBECONFIG", Path.join(dir, "caller-kubeconfig")},
      {"DOCKER_HOST", "unix://#{dir}/no-docker.sock"},
      {"FAKE_FAIL", fail},
      {"KIND_CLUSTER_NAME", nil},
      {"BASH_ENV", nil},
      {"XDG_CACHE_HOME", nil},
      {"XDG_CONFIG_HOME", nil},
      {"XDG_DATA_HOME", nil}
      | @clean_env
    ]

    before = tree(repo)
    kube = tree(Path.join(dir, "home/.kube"))
    caller = File.read!(Path.join(dir, "caller-kubeconfig"))

    {out, code} =
      System.cmd("timeout", ["-k", "5", "60", Path.join(repo, "scripts/ci/kind.sh")],
        cd: repo,
        env: env,
        stderr_to_stdout: true
      )

    calls = calls(dir)
    refute code in [124, 137], "kind.sh did not stop in 60 s with fake commands: #{out}"

    # These rules are correct for each run.
    assert tree(Path.join(dir, "home/.kube")) == kube, "kind.sh changed ~/.kube"
    assert File.read!(Path.join(dir, "caller-kubeconfig")) == caller
    assert tree(repo) == before, "kind.sh changed files in the repository"
    assert File.ls!(Path.join(dir, "tmp")) == [], "kind.sh left temporary files"
    assert_calls(dir, calls)
    {out, code, calls}
  end

  defp tree(dir) do
    for path <- dir |> Path.join("**") |> Path.wildcard(match_dot: true),
        not String.contains?(path, "/.git/"),
        File.regular?(path),
        into: %{},
        do: {path, :erlang.md5(File.read!(path))}
  end

  defp calls(dir) do
    for record <- dir |> Path.join("calls.log") |> File.read!() |> String.split("\x1e"),
        record != "" do
      [name, _kubeconfig | args] = String.split(record, "\x1f")
      {name, args}
    end
  end

  defp only(calls, name, prefix),
    do: for({^name, args} <- calls, List.starts_with?(args, prefix), do: args)

  # The value of an option: "--name N" or "--name=N". Words after "--" are not options.
  defp option(args, name) do
    args = Enum.take_while(args, &(&1 != "--"))

    Enum.find_value(Enum.with_index(args), fn {arg, index} ->
      cond do
        arg == name -> Enum.at(args, index + 1)
        String.starts_with?(arg, name <> "=") -> String.replace_prefix(arg, name <> "=", "")
        true -> nil
      end
    end)
  end

  # The rules for each command that the script called.
  defp assert_calls(dir, calls) do
    names = Enum.map(calls, &elem(&1, 0))
    refute "path-kind" in names, "kind.sh ran the kind of the PATH: #{inspect(calls)}"
    refute "sudo" in names

    creates = only(calls, "kind", ["create", "cluster"])
    assert length(creates) <= 1, "more than one cluster: #{inspect(creates)}"
    for create <- creates, do: assert_create(dir, create)

    create = List.first(creates, [])
    file = option(create, "--kubeconfig")
    name = option(create, "--name")

    for {tool, args} <- calls do
      assert_kubeconfig(tool, args, file)
      assert_cluster_name(tool, args, name)
      assert_images(tool, args)
      refute "push" in args or "--push" in args or "login" in args, "#{tool} #{inspect(args)}"
    end
  end

  defp assert_create(dir, args) do
    file = option(args, "--kubeconfig")
    name = option(args, "--name")
    assert is_binary(name) and name =~ ~r/\A[a-z0-9][a-z0-9.-]*\z/, "no --name: #{inspect(args)}"
    assert is_binary(file), "kind create cluster has no --kubeconfig: #{inspect(args)}"
    assert String.starts_with?(file, Path.join(dir, "tmp") <> "/"), "not temporary: #{file}"
  end

  defp assert_kubeconfig(tool, args, file) when tool in ["kubectl", "helm"] do
    assert file != nil, "#{tool} runs with no cluster of kind.sh: #{inspect(args)}"
    assert option(args, "--kubeconfig") == file, "wrong kubeconfig: #{tool} #{inspect(args)}"
  end

  defp assert_kubeconfig("kind", [sub, object | _] = args, file)
       when {sub, object} in [{"delete", "cluster"}, {"export", "kubeconfig"}] do
    assert option(args, "--kubeconfig") == file, "wrong kubeconfig: kind #{inspect(args)}"
  end

  defp assert_kubeconfig(_tool, _args, _file), do: :ok

  defp assert_cluster_name("kind", [sub, object | _] = args, name)
       when sub in ["delete", "export", "load"] or
              {sub, object} in [{"get", "nodes"}, {"get", "kubeconfig"}] do
    refute {sub, object} == {"delete", "clusters"}, "kind delete clusters: #{inspect(args)}"
    assert option(args, "--name") == name, "another cluster: kind #{inspect(args)}"
  end

  defp assert_cluster_name(_tool, _args, _name), do: :ok

  defp assert_images("docker", ["pull" | args]) do
    assert List.last(args) =~ @pinned, "no digest: docker pull #{inspect(args)}"
  end

  defp assert_images(tool, args) when tool in ["kubectl", "kind"] do
    image = option(args, "--image")
    if image, do: assert(image =~ @pinned, "no digest: #{tool} #{inspect(args)}")
  end

  defp assert_images(_tool, _args), do: :ok

  # Delete runs one time, after create, for the same cluster.
  defp assert_removed(calls) do
    kind = for {"kind", [sub, "cluster" | _]} <- calls, sub in ["create", "delete"], do: sub
    assert kind == ["create", "delete"], "create and delete are not a pair: #{inspect(kind)}"
  end

  # --- the runs ------------------------------------------------------------------------

  describe "kind.sh with fake commands: the kind binary" do
    setup :sandbox

    test "a kind with a wrong SHA-256 never runs", context do
      # The copy of the script has the real sum, and curl gives the fake kind.
      {out, code, calls} = run(context, nil)
      assert code != 0
      assert Enum.any?(calls, &match?({"curl", _}, &1)), "kind.sh did not download kind: #{out}"
      assert only(calls, "kind", []) == [], "kind.sh ran a kind with a wrong sum"
      assert only(calls, "kubectl", []) == []
      assert only(calls, "helm", []) == []
    end

    test "a failed download stops the script", context do
      accept_fake_kind(context)
      {_out, code, calls} = run(context, "curl")
      assert code != 0
      assert only(calls, "kind", []) == []
      assert only(calls, "kubectl", []) == []
    end

    test "the download URL has an exact version", context do
      accept_fake_kind(context)
      {_out, _code, calls} = run(context, "kubectl")

      urls =
        for {"curl", args} <- calls,
            url <- args,
            url =~ ~r/\Ahttp.*kind-(linux|darwin)-/,
            do: url

      assert urls != []

      for url <- urls do
        assert url =~ ~r{\Ahttps://}
        assert url =~ ~r{/v\d+\.\d+\.\d+/}, "no exact version: #{url}"
      end
    end
  end

  describe "kind.sh with fake commands: the cluster" do
    setup :sandbox

    setup context do
      accept_fake_kind(context)
      :ok
    end

    test "after a kubectl error, it removes the cluster that it made", context do
      {out, code, calls} = run(context, "kubectl")
      assert code != 0, "kind.sh passed with a kubectl that always fails: #{out}"
      assert Enum.any?(calls, &match?({"kubectl", _}, &1))
      assert_removed(calls)
    end

    for tool <- ["helm", "docker"] do
      test "after an error of #{tool}, it removes only a cluster that it made", context do
        {out, code, calls} = run(context, unquote(tool))
        assert code != 0, "kind.sh passed with a #{unquote(tool)} that always fails: #{out}"
        if only(calls, "kind", ["create", "cluster"]) != [], do: assert_removed(calls)
      end
    end

    test "after a failed create, it deletes no cluster", context do
      {_out, code, calls} = run(context, "kind-create")
      assert code != 0
      assert [_] = only(calls, "kind", ["create", "cluster"])
      assert only(calls, "kind", ["delete"]) == []
      assert only(calls, "kubectl", []) == []
      assert only(calls, "helm", []) == []
    end

    test "commands that exit 0 with no proof do not give a pass", context do
      {out, code, calls} = run(context, nil)
      assert code != 0, "kind.sh passed with no cluster at all: #{out}"
      assert_removed(calls)
    end

    test "the node image has a digest", %{dir: dir} = context do
      {_out, _code, calls} = run(context, "kubectl")
      [create] = only(calls, "kind", ["create", "cluster"])
      config = Path.join(dir, "kind-config.yaml")
      config = if File.regular?(config), do: yaml_code(File.read!(config)), else: ""
      nodes = max(length(Regex.scan(~r/\brole:/, config)), 1)

      images =
        case option(create, "--image") do
          nil -> ~r/\bimage:[ \t]*(\S+)/ |> Regex.scan(config) |> Enum.map(&List.last/1)
          image -> List.duplicate(image, nodes)
        end

      assert length(images) == nodes, "a node has no image: #{inspect(create)}\n#{config}"

      for image <- images,
          do: assert(unquoted(image) =~ ~r/\Akindest\/node:v\d+\.\d+\.\d+@sha256:[0-9a-f]{64}\z/)
    end

    test "no secret value of the repository goes to the cluster", %{dir: dir} = context do
      {_out, _code, calls} = run(context, nil)
      input = Path.join(dir, "kubectl-input")
      assert File.regular?(input), "kubectl got no file: #{inspect(calls)}"
      sent = File.read!(input) <> inspect(calls, limit: :infinity, printable_limit: :infinity)

      for secret <- repo_secrets(),
          do: refute(String.contains?(sent, secret), "a secret value of the repository is used")
    end
  end

  # --- the text of kind.sh ----------------------------------------------------------------

  describe "the text of kind.sh" do
    test "the script is executable and stops on an error" do
      code = script_code()
      assert Bitwise.band(File.stat!(@script).mode, 0o111) != 0
      assert code =~ ~r/^set -euo pipefail\b/m
      assert code =~ ~r/^\s*trap\s.*\bEXIT\b/m
    end

    test "each kubectl and helm command has --kubeconfig" do
      # The detector finds the bad forms and accepts the good forms.
      assert [_] = commands_without_kubeconfig("kubectl get pods")
      assert [_] = commands_without_kubeconfig("x=$(helm upgrade a b)")
      assert [_] = commands_without_kubeconfig("k() { kubectl \"$@\"; }")
      assert [] = commands_without_kubeconfig(~S|k() { kubectl --kubeconfig "$f" "$@"; }|)
      assert [] = commands_without_kubeconfig("H=(helm --kubeconfig \"$f\") # deploy/helm/x")

      code = Enum.map_join(shell_files(), "\n", fn {_path, text} -> shell_code(text) end)
      assert code =~ ~r/\bkubectl --kubeconfig[= ]/
      assert code =~ ~r/\bhelm --kubeconfig[= ]/
      assert commands_without_kubeconfig(code) == []
    end

    test "each kind command that writes a kubeconfig has --kubeconfig" do
      lines = String.split(script_code(), "\n")

      for command <- ["create cluster", "delete cluster"] do
        found = Enum.filter(lines, &String.contains?(&1, command))
        assert found != [], "kind.sh has no #{command}"

        for line <- found do
          assert line =~ ~r/--kubeconfig[= ]/, "no --kubeconfig: #{line}"
          assert line =~ ~r/--name[= ]/, "no --name: #{line}"
        end
      end

      refute script_code() =~ ~r/delete clusters\b/
    end

    test "no file uses ~/.kube, an absolute tool path or a new PATH" do
      for {path, text} <- [{"scripts/ci/kind.sh", read!(@script)} | manifests()] do
        refute text =~ ~r{\.kube(/|\b)(?!rnetes)}, "#{path} names .kube"
        refute text =~ ~r{/bin/(kubectl|helm|kind|docker)\b}, "#{path} has an absolute tool path"
      end

      refute script_code() =~ ~r/\bPATH=(?!.*\$\{?PATH\b)/
    end

    test "it pushes nothing and does no login to a registry" do
      for {path, text} <- shell_files(), code = shell_code(text) do
        refute code =~ ~r/\b(docker|podman|helm|oras|crane|image|buildx|git)\b.*\spush\b/, path
        refute code =~ ~r/--push\b|type=registry|\bpush=true\b/, path
        refute code =~ ~r/\b(docker|registry|podman|oras|crane)\s+login\b/, path
        refute code =~ ~r/\b(skopeo|cosign|gh)\s+[a-z]/, path
      end
    end

    test "it does not remove Docker objects of other projects" do
      refute script_code() =~ ~r/\bprune\b/
    end

    test "kubectl and helm use no remote file, chart or repository" do
      for {path, text} <- shell_files(), code = shell_code(text) do
        refute code =~ ~r/(-f|--filename)[= ]*["']?https?:/, path
        refute code =~ ~r/\boci:\/\//, path
        refute code =~ ~r/\brepo add\b|--repo\b/, path
      end
    end

    test "each image in --image and docker pull has a digest" do
      code = script_code()

      images =
        ~r/(?:--image[= ]|\bdocker pull (?:-\S+ )*)["']?([^\s"')]+)/
        |> Regex.scan(code, capture: :all_but_first)
        |> List.flatten()

      for image <- images do
        value =
          case Regex.run(~r/\A\$\{?(\w+)\}?\z/, image) do
            [_, name] -> assigned(code, name)
            nil -> image
          end

        assert value =~ @pinned, "no digest: #{image} (#{value})"
      end
    end

    test "it makes the secrets at run time and does not print the commands" do
      code = script_code()
      assert code =~ ~r{\bopenssl rand\b|/dev/urandom\b}
      refute code =~ ~r/^\s*set -\w*x|\bbash -\w*x|\bxtrace\b/m
    end

    test "it labels the namespace restricted and keeps the NetworkPolicy on" do
      text = Enum.map_join([{"", read!(@script)} | manifests()], "\n", &elem(&1, 1))
      assert text =~ ~r{pod-security\.kubernetes\.io/enforce["']?(=|:[ ]*)["']?restricted\b}
      refute text =~ ~r/networkPolicy\.enabled=["']?false/
      refute text =~ ~r/^networkPolicy:[ ]*\n(?:[ ]+.*\n)*?[ ]+enabled:[ ]*["']?false/m
    end

    test "it has a helm upgrade and a helm rollback" do
      code = script_code()
      assert code =~ ~r/\bupgrade\b/
      assert code =~ ~r/\brollback\b/
      assert code =~ ~r/\bimage\.digest\b/
    end
  end

  defp assigned(code, name) do
    case Regex.run(~r/(?:^|\s)#{name}=["']?([^\s"']+)/m, code) do
      [_, value] -> value
      nil -> flunk("kind.sh has no literal value for $#{name}")
    end
  end

  # --- deploy/kind ----------------------------------------------------------------------------

  describe "the files in deploy/kind" do
    test "each image has a digest" do
      for {path, text} <- manifests() do
        images =
          ~r/^[ \t-]*["']?image["']?:[ \t]*(\S+)|^FROM[ \t]+(?:--\S+[ \t]+)*(\S+)/m
          |> Regex.scan(yaml_code(text), capture: :all_but_first)
          |> Enum.map(&List.last/1)

        for image <- images do
          image = image |> unquoted() |> String.trim_trailing(",")
          assert image =~ @pinned, "#{path}: no digest: #{image}"
        end
      end
    end

    test "no file, also not kind.sh or kind.yml, has a secret value" do
      # The detector finds the bad forms and accepts the good forms.
      for bad <- [
            "password: abc",
            ~s("secret": "abc"),
            "MQTT_PASSWORD=abc",
            ~s({ "type": "password", "value": "abc" }),
            "- name: KC_BOOTSTRAP_ADMIN_PASSWORD\n  value: abc"
          ],
          do: assert([_ | _] = literal_secrets(bad), bad)

      for good <- [
            "existingSecret: mqtt-lens-secrets",
            ~s("secret": "${OIDC_CLIENT_SECRET}"),
            "password: @PASSWORD@",
            ~s(password="$(openssl rand -hex 16\)"),
            ~s({ "type": "password", "value": "__USER_PASSWORD__" }),
            "- name: KC_BOOTSTRAP_ADMIN_PASSWORD\n  valueFrom:\n    secretKeyRef:",
            ~s(client_secret_file = "/run/secrets/mqtt-lens/oidc_client_secret")
          ],
          do: assert(literal_secrets(good) == [], good)

      own = [{"scripts/ci/kind.sh", script_code()}, {".github/workflows/kind.yml", workflow()}]

      for {path, text} <- own ++ manifests() do
        assert literal_secrets(text) == [], "#{path} has a secret value"
        refute text =~ ~r/^\s*kind:\s*["']?Secret\b/m, "#{path} has a Secret object"
        refute text =~ "PRIVATE KEY", "#{path} has a private key"
        for secret <- repo_secrets(), do: refute(String.contains?(text, secret), path)
      end
    end
  end

  # --- .github/workflows/kind.yml ---------------------------------------------------------------

  describe "the workflow kind.yml" do
    test "runs make kind on each pull request" do
      yml = workflow()

      # "pull_request:" with no value and no nested filter (branches, paths, types).
      assert yml =~ ~r/^on:\s*\n(?:[ ]+.*\n|\s*\n)*?  pull_request:[ ]*\n(?![ ]{3,}\S)/m
      refute yml =~ "pull_request_target"
      refute yml =~ "workflow_run"
      assert yml =~ ~r/\bmake kind\b/
      refute yml =~ ~r/continue-on-error:\s*true/
      refute yml =~ ~r/\bmake kind\b.*\|\|/
    end

    test "has the permission contents: read and no other permission" do
      yml = workflow()
      assert yml =~ ~r/^permissions:[ ]*\n  contents: read[ ]*\n(?![ ]+\S)/m

      # A job must not set its own permissions.
      assert length(Regex.scan(~r/^\s*permissions:/m, yml)) == 1
    end

    test "uses no secrets, no registry login and no push" do
      yml = workflow()
      refute yml =~ ~r/\bsecrets\b/i
      refute yml =~ ~r/\bgithub\.token\b|GITHUB_TOKEN/
      refute yml =~ ~r/login|push:[ ]*true|\b(docker|helm|git) push\b/
      assert yml =~ ~r/persist-credentials:[ ]*false/
    end

    test "pins each action by commit SHA and has a time limit" do
      yml = workflow()
      uses = Regex.scan(~r/\buses:\s*(\S+)/, yml, capture: :all_but_first)
      assert uses != []

      for [action] <- uses do
        assert action =~ ~r/\A[\w.-]+\/[\w.\/-]+@[0-9a-f]{40}\z/, "no commit SHA: #{action}"
      end

      assert yml =~ ~r/^\s+timeout-minutes:[ ]*\d+/m
      refute yml =~ ~r/runs-on:.*latest/
    end
  end

  # --- Makefile ------------------------------------------------------------------------------------

  describe "the Makefile" do
    test "make kind runs scripts/ci/kind.sh" do
      {out, code} = make_n("kind")
      assert code == 0, out
      assert out =~ ~r{^(bash )?scripts/ci/kind\.sh\s*$}m
      assert File.read!(Path.join(@root, "Makefile")) =~ ~r/^\.PHONY:.*\bkind\b/m
    end

    test "make check does not make a cluster" do
      {out, code} = make_n("check")
      assert code == 0, out
      assert out =~ "mix test"
      refute out =~ ~r/kind\.sh|make kind/
    end
  end
end
