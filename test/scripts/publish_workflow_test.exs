defmodule MqttLens.PublishWorkflowTest.Sim do
  @moduledoc false
  # A small simulator of GitHub Actions for publish.yml. It has only the functions that the
  # contract of MqttLens.PublishWorkflowTest (below) names. An unknown function raises an error.
  #
  # The log has one line for each event: job, kind and data. Kinds:
  #   image-build   a build of build-push-action with no push (JSON)
  #   image-push    a build of build-push-action with a push (JSON)
  #   image-check   the argument of scripts/ci/image-check.sh
  #   docker-push   a push with the docker command
  #   helm          the arguments of each helm command
  #   chart-push    the reference of the pushed chart
  #   sign          the reference that cosign signs

  @image "ghcr.io/billygrande/mqtt-lens"
  @charts "ghcr.io/billygrande/charts"
  @image_digest "sha256:" <> String.duplicate("a", 64)
  @chart_digest "sha256:" <> String.duplicate("b", 64)
  @local_digest "sha256:" <> String.duplicate("c", 64)
  @token "sim-token"

  @not_simulated [
    "if",
    "continue-on-error",
    "strategy",
    "defaults",
    "container",
    "services",
    "working-directory"
  ]

  @git_env [
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_AUTHOR_NAME", "Test Author"},
    {"GIT_AUTHOR_EMAIL", "test@example.invalid"},
    {"GIT_COMMITTER_NAME", "Test Author"},
    {"GIT_COMMITTER_EMAIL", "test@example.invalid"}
  ]

  # Values of the machine that must not reach a step.
  @unset [
    "GITHUB_TOKEN",
    "GH_TOKEN",
    "DOCKER_CONFIG",
    "DOCKER_HOST",
    "REGISTRY_AUTH_FILE",
    "COSIGN_YES",
    "COSIGN_KEY",
    "COSIGN_PRIVATE_KEY",
    "COSIGN_PASSWORD",
    "HELM_CACHE_HOME",
    "HELM_CONFIG_HOME",
    "HELM_DATA_HOME",
    "HELM_PLUGINS",
    "HELM_REGISTRY_CONFIG",
    "HELM_REPOSITORY_CONFIG",
    "HELM_REPOSITORY_CACHE",
    "HELM_KUBECONTEXT",
    "HELM_NAMESPACE",
    "XDG_CACHE_HOME",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "BASH_ENV",
    "CHART_DIR"
  ]

  # --- fake commands ---------------------------------------------------------------------

  # Shared code: the log and the answer of the registry. The registry has a private
  # package, so a question with no login gets "denied".
  @common ~S"""
  log() { printf '%s\t%s\t%s\n' "$SIM_JOB" "$1" "$(printf '%s' "$2" | tr '\n\t' '  ')" >> "$SIM_LOG"; }
  registry() {
    [ -e "$HOME/.sim-login" ] || { echo denied; return; }
    case "$1" in
      *@sha256:*) echo present; return ;;
      "$SIM_IMAGE:$SIM_VERSION") if [ -e "$SIM_STATE/image" ]; then echo present; else echo "$SIM_IMAGE_STATE"; fi ;;
      "$SIM_CHARTS/mqtt-lens:$SIM_VERSION") if [ -e "$SIM_STATE/chart.tgz" ]; then echo present; else echo "$SIM_CHART_STATE"; fi ;;
      *) echo absent ;;
    esac
  }
  answer() { # state ref not-found-text
    case "$1" in
      present) echo "Name: $2"; exit 0 ;;
      absent) echo "$3" >&2; exit 1 ;;
      denied) echo "Error: $2: 403 Forbidden: denied: requested access to the resource is denied" >&2; exit 1 ;;
      timeout) echo "Error: $2: dial tcp: lookup ghcr.io: i/o timeout" >&2; exit 1 ;;
      503) echo "Error: $2: unexpected status from HEAD request: 503 Service Unavailable" >&2; exit 1 ;;
    esac
    exit 98
  }
  """

  @docker ~S"""
  ref=""
  for a in "$@"; do case "$a" in ghcr.io/*) ref="$a" ;; esac; done
  case " $* " in
    *" login "*) cat > /dev/null; touch "$HOME/.sim-login" ;;
    *" push "* | *" --push "* | *"imagetools create"* | *"type=registry"*) log docker-push "$*" ;;
    *" manifest inspect "*) answer "$(registry "$ref")" "$ref" "manifest unknown" ;;
    *"imagetools inspect"* | *" pull "*) answer "$(registry "$ref")" "$ref" "ERROR: $ref: not found" ;;
    *" inspect "*) [ -z "$ref" ] || { echo "Error: No such image: $ref" >&2; exit 1; } ;;
  esac
  exit 0
  """

  @helm ~S"""
  log helm "$*"
  oci="" version="" package="" prev=""
  for a in "$@"; do
    case "$a" in
      oci://*) oci="${a#oci://}" ;;
      --version=*) version="${a#--version=}" ;;
      *.tgz) package="$a" ;;
    esac
    [ "$prev" != "--version" ] || version="$a"
    prev="$a"
  done
  case "${1:-}" in
    push)
      name="$(basename "$package" .tgz)"
      ref="$oci/mqtt-lens:${name#mqtt-lens-}"
      log chart-push "$ref"
      [ -e "$HOME/.sim-login" ] || { echo "Error: denied" >&2; exit 1; }
      [ "$SIM_PUSH_CODE" = 0 ] || { echo "Error: 503 Service Unavailable" >&2; exit "$SIM_PUSH_CODE"; }
      cp "$package" "$SIM_STATE/chart.tgz" || exit 1
      printf 'Pushed: %s\nDigest: %s\n' "$ref" "$SIM_CHART_DIGEST" >&"$SIM_HELM_STREAM"
      exit 0
      ;;
    registry)
      [ "${2:-}" = login ] && { cat > /dev/null; touch "$HOME/.sim-login"; }
      exit 0
      ;;
    show | inspect | pull | fetch)
      if [ -n "$oci" ]; then
        case "${oci##*/}" in *:*) ref="$oci" ;; *) ref="$oci:$version" ;; esac
        answer "$(registry "$ref")" "$ref" "Error: failed to perform \"FetchReference\" on source: $ref: not found"
      fi
      ;;
    lint | template | package | version | dependency | "") ;;
    *) echo "helm $1 is not permitted in this test" >&2; exit 97 ;;
  esac
  [ -n "$SIM_REAL_HELM" ] || { echo "the real helm is not on PATH" >&2; exit 96; }
  exec "$SIM_REAL_HELM" "$@"
  """

  @cosign ~S"""
  [ -e "$HOME/.sim-cosign" ] || { echo "cosign: command not found" >&2; exit 127; }
  [ "${1:-}" = sign ] || exit 0
  [ -e "$HOME/.sim-login" ] || { echo "Error: denied" >&2; exit 1; }
  yes="${COSIGN_YES:-}"
  for a in "$@"; do
    case "$a" in
      --yes | -y | --yes=true) yes=true ;;
      --key | --key=* | --sk) echo "Error: a key is not permitted" >&2; exit 1 ;;
    esac
  done
  [ "$yes" = true ] || { echo "Error: no --yes: the prompt gets no answer" >&2; exit 1; }
  for a in "$@"; do case "$a" in ghcr.io/*) log sign "$a" ;; esac; done
  exit 0
  """

  @blocked ~S"""
  echo "$(basename "$0") is not simulated (see the contract in publish_workflow_test.exs)" >&2
  exit 97
  """

  @blocked_names [
    "curl",
    "wget",
    "gh",
    "crane",
    "skopeo",
    "oras",
    "regctl",
    "kubectl",
    "kind",
    "podman",
    # The runner has no Elixir and no Erlang (ml-40j.5).
    "mix",
    "elixir",
    "iex",
    "erl",
    "escript"
  ]

  @image_check ~S"""
  #!/usr/bin/env bash
  printf '%s\timage-check\t%s\n' "$SIM_JOB" "${1:-}" >> "$SIM_LOG"
  exit "$SIM_IMAGE_CHECK"
  """

  # --- fixture chart -----------------------------------------------------------------------

  # It has more than one key with the names version, tag and digest. Only the keys of the
  # contract can change.
  def fixture do
    %{
      "Chart.yaml" => """
      # version: a comment
      apiVersion: v2
      name: mqtt-lens
      description: Fixture chart of the publish tests
      type: application
      icon: https://example.com/icon.png
      annotations:
        example.com/version: "0.0.1"
        version: "0.0.2"
      # The publish workflow sets the two versions.
      version: 0.0.0
      appVersion: "0.0.0"
      """,
      "values.yaml" => """
      # digest: a comment
      proxy:
        tag: ""
        digest: ""
        version: 9.9.9
      image:
        repository: ghcr.io/billygrande/mqtt-lens
        # Empty: the appVersion.
        tag: ""
        # Empty: the tag.
        digest: ""
      sidecar:
        image:
          repository: example.com/sidecar
          digest: ""
      """,
      "templates/configmap.yaml" => """
      apiVersion: v1
      kind: ConfigMap
      metadata:
        name: mqtt-lens
      data:
        image: "{{ .Values.image.repository }}@{{ .Values.image.digest }}"
      """
    }
  end

  @doc """
  A mix.exs with the given version line. The other lines have versions that are not the
  version of the project.
  """
  def mix_exs(version_line) do
    """
    defmodule Fixture.MixProject do
      use Mix.Project

      def project do
        [
          app: :fixture,
    #{version_line}
          elixir: "~> 1.20",
          deps: [{:one, "~> 9.8.7"}, {:two, "6.5.4"}]
        ]
      end
    end
    """
  end

  # --- small helpers -----------------------------------------------------------------------

  def not_simulated, do: @not_simulated

  def yaml!(text) do
    {:ok, _} = Application.ensure_all_started(:yamerl)
    YamlElixir.read_from_string!(text)
  end

  def events(result, kind), do: Enum.filter(result.events, &(&1.kind == kind))
  def json(event), do: JSON.decode!(event.data)

  @doc "The files, Chart.yaml and values.yaml of a chart package."
  def package(path) do
    {:ok, files} = :erl_tar.extract(String.to_charlist(path), [:memory, :compressed])
    files = Map.new(files, fn {name, content} -> {to_string(name), content} end)

    %{
      files: files |> Map.keys() |> Enum.sort(),
      chart: yaml!(files["mqtt-lens/Chart.yaml"]),
      values: yaml!(files["mqtt-lens/values.yaml"])
    }
  end

  @doc "The filter patterns of GitHub Actions: the last pattern that matches decides."
  def tag_match?(patterns, tag) do
    Enum.reduce(patterns, false, fn
      "!" <> pattern, acc -> acc and not Regex.match?(glob(pattern), tag)
      pattern, acc -> acc or Regex.match?(glob(pattern), tag)
    end)
  end

  # "*" has no "/", "**" has all characters. "?", "+" and "[]" are as in a regex.
  defp glob(pattern) do
    source =
      Regex.replace(~r/\*\*|\*|\[[^\]]*\]|[?+]|[^*?+\[]/, pattern, fn
        "**" -> ".*"
        "*" -> "[^/]*"
        "[" <> _ = set when set != "[" -> set
        c when c in ["?", "+"] -> c
        c -> Regex.escape(c)
      end)

    Regex.compile!("\\A(?:" <> source <> ")\\z")
  end

  defp git!(cwd, args) do
    case System.cmd("git", args, cd: cwd, env: @git_env, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      {out, code} -> raise "git #{Enum.join(args, " ")} stopped with #{code}: #{out}"
    end
  end

  defp write!(path, content, mode \\ 0o644) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, mode)
  end

  defp mkdir!(path) do
    File.mkdir_p!(path)
    path
  end

  defp write_repo!(repo, script, chart_files) do
    write!(Path.join(repo, "scripts/ci/image-check.sh"), @image_check, 0o755)
    if script, do: write!(Path.join(repo, "scripts/ci/publish-chart.sh"), script, 0o755)

    for {name, content} <- Map.merge(fixture(), chart_files) do
      write!(Path.join([repo, "deploy/helm/mqtt-lens", name]), content)
    end
  end

  defp commit!(repo, message) do
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "--allow-empty", "-m", message])
    git!(repo, ["rev-parse", "HEAD"])
  end

  defp write_fakes!(dir) do
    bin = Path.join(dir, "bin")
    fakes = [{"docker", @docker}, {"helm", @helm}, {"cosign", @cosign}]
    blocked = for name <- @blocked_names, do: {name, @blocked}

    for {name, code} <- fakes ++ blocked do
      write!(Path.join(bin, name), "#!/usr/bin/env bash\n" <> @common <> code, 0o755)
    end

    bin
  end

  # The environment that all steps get.
  defp base_env(dir, version, opts) do
    bin = write_fakes!(dir)
    log = Path.join(dir, "log")
    File.write!(log, "")

    sim = %{
      "SIM_LOG" => log,
      "SIM_STATE" => mkdir!(Path.join(dir, "state")),
      "SIM_VERSION" => version,
      "SIM_IMAGE" => @image,
      "SIM_CHARTS" => @charts,
      "SIM_CHART_DIGEST" => @chart_digest,
      "SIM_IMAGE_STATE" => Keyword.get(opts, :image, "absent"),
      "SIM_CHART_STATE" => Keyword.get(opts, :chart, "absent"),
      "SIM_IMAGE_CHECK" => to_string(Keyword.get(opts, :image_check, 0)),
      "SIM_HELM_STREAM" => to_string(Keyword.get(opts, :helm_stream, 2)),
      "SIM_PUSH_CODE" => to_string(Keyword.get(opts, :push_code, 0)),
      "SIM_REAL_HELM" => System.find_executable("helm") || "",
      "KUBECONFIG" => "/dev/null",
      "PATH" => bin <> ":" <> System.get_env("PATH", "")
    }

    @unset |> Map.new(&{&1, nil}) |> Map.merge(Map.new(@git_env)) |> Map.merge(sim)
  end

  # stdin is empty, as on a runner.
  defp bash(args, cwd, env) do
    System.cmd("bash", ["-c", ~s(exec timeout 60 "$@" < /dev/null), "sim" | args],
      cd: cwd,
      env: Map.to_list(env),
      stderr_to_stdout: true
    )
  end

  defp read_events(env) do
    for line <- env["SIM_LOG"] |> File.read!() |> String.split("\n", trim: true) do
      [job, kind, data] = String.split(line, "\t", parts: 3)
      %{job: job, kind: kind, data: data}
    end
  end

  # --- run of the script alone ---------------------------------------------------------------

  def script(dir, script, args, opts \\ []) do
    repo = mkdir!(Path.join(dir, "repo"))
    write_repo!(repo, script, Keyword.get(opts, :chart_files, %{}))
    git!(repo, ["init", "-q", "-b", "main"])
    commit!(repo, "fixture")

    home = mkdir!(Path.join(dir, "home"))
    File.write!(Path.join(home, ".sim-login"), "")

    env =
      dir
      |> base_env("1.2.3", opts)
      |> Map.merge(%{
        "SIM_JOB" => "script",
        "HOME" => home,
        "TMPDIR" => mkdir!(Path.join(dir, "tmp")),
        "RUNNER_TEMP" => mkdir!(Path.join(dir, "runner-temp")),
        "GITHUB_OUTPUT" => Path.join(dir, "output"),
        "GITHUB_STEP_SUMMARY" => Path.join(dir, "summary")
      })

    {out, code} = bash([Path.join(repo, "scripts/ci/publish-chart.sh") | args], repo, env)

    %{
      out: out,
      code: code,
      events: read_events(env),
      status: git!(repo, ["status", "--porcelain", "--ignored"]),
      pushed_chart: Path.join(env["SIM_STATE"], "chart.tgz")
    }
  end

  # --- run of the workflow --------------------------------------------------------------------

  @doc """
  Runs the workflow for a tag. Options: `:commit` (`:head` or `:old` on main, `:side` not on
  main), `:extra_tag` (a second tag on the same commit), `:image` and `:chart` (the answer
  of the registry), `:image_check` (exit code), `:helm_stream`, `:script` and `:mix` (the
  text of mix.exs, or nil for no file; the default has the version 1.2.3).

  `failures` has the step that failed in each failed job: the job, the step, its index and
  its output.
  """
  def run(dir, workflow, opts) do
    tag = Keyword.fetch!(opts, :tag)
    mkdir!(dir)
    {origin, sha} = origin!(dir, tag, opts)
    env = base_env(dir, String.trim_leading(tag, "v"), opts)

    sim = %{dir: dir, origin: origin, sha: sha, tag: tag, env: env, workflow: workflow}
    {jobs, out} = run_jobs(workflow["jobs"], sim, %{}, "")

    %{
      jobs: Map.new(jobs, fn {id, job} -> {id, job.status} end),
      failures: for({id, %{failed: %{} = failed}} <- jobs, do: Map.put(failed, :job, id)),
      out: out,
      events: read_events(env),
      pushed_chart: Path.join(env["SIM_STATE"], "chart.tgz")
    }
  end

  defp origin!(dir, tag, opts) do
    seed = mkdir!(Path.join(dir, "seed"))
    git!(seed, ["init", "-q", "-b", "main"])
    write_repo!(seed, opts[:script], %{})
    mix = Keyword.get(opts, :mix, mix_exs(~s(      version: "1.2.3",)))
    if mix, do: write!(Path.join(seed, "mix.exs"), mix)
    old = commit!(seed, "old")
    git!(seed, ["checkout", "-q", "-b", "evil/origin/main"])
    side = commit!(seed, "side")
    git!(seed, ["checkout", "-q", "main"])
    head = commit!(seed, "head")

    sha = Map.fetch!(%{head: head, old: old, side: side}, Keyword.get(opts, :commit, :head))
    for name <- [tag, opts[:extra_tag]], name, do: git!(seed, ["tag", name, sha])

    origin = Path.join(dir, "origin.git")
    git!(dir, ["clone", "-q", "--bare", seed, origin])
    {"file://" <> origin, sha}
  end

  # Runs each job when all jobs in its "needs" have a result.
  defp run_jobs(jobs, _sim, done, out) when map_size(jobs) == map_size(done), do: {done, out}

  defp run_jobs(jobs, sim, done, out) do
    {id, job} =
      Enum.find(jobs, fn {id, job} ->
        not Map.has_key?(done, id) and Enum.all?(needs(job), &Map.has_key?(done, &1))
      end) || raise "the needs of the jobs are not possible"

    if Enum.all?(needs(job), &(done[&1].status == :success)) do
      {result, job_out} = run_job(id, job, sim, done)
      run_jobs(jobs, sim, Map.put(done, id, result), out <> job_out)
    else
      run_jobs(jobs, sim, Map.put(done, id, %{status: :skipped, outputs: %{}}), out)
    end
  end

  defp needs(job), do: List.wrap(job["needs"])

  defp run_job(id, job, sim, done) do
    if job["uses"], do: raise("the job #{id} has \"uses\"")
    refuse_not_simulated!(job)
    dir = Path.join([sim.dir, "jobs", id])

    paths = %{
      "HOME" => mkdir!(Path.join(dir, "home")),
      "TMPDIR" => mkdir!(Path.join(dir, "tmp")),
      "RUNNER_TEMP" => mkdir!(Path.join(dir, "runner-temp")),
      "GITHUB_WORKSPACE" => mkdir!(Path.join(dir, "work"))
    }

    needs = Map.new(needs(job), &{&1, %{"outputs" => done[&1].outputs, "result" => "success"}})

    state = %{
      sim: sim,
      dir: dir,
      work: paths["GITHUB_WORKSPACE"],
      status: :success,
      failed: nil,
      out: "",
      env: sim.env |> Map.merge(paths) |> Map.merge(github_env(sim, id)),
      vars: %{},
      context: %{
        "github" => github(sim, id),
        "secrets" => %{"GITHUB_TOKEN" => @token},
        "runner" => %{"temp" => paths["RUNNER_TEMP"], "os" => "Linux", "arch" => "X64"},
        "needs" => needs,
        "steps" => %{},
        "env" => %{}
      }
    }

    state = state |> put_vars(sim.workflow["env"]) |> put_vars(job["env"])
    state = Enum.reduce_while(Enum.with_index(job["steps"]), state, &run_step/2)

    outputs =
      for {key, value} <- job["outputs"] || %{}, into: %{}, do: {key, eval(value, state.context)}

    {%{status: state.status, failed: state.failed, outputs: outputs}, state.out}
  end

  defp github(sim, job) do
    %{
      "ref_name" => sim.tag,
      "ref" => "refs/tags/" <> sim.tag,
      "ref_type" => "tag",
      "sha" => sim.sha,
      "event_name" => "push",
      "repository" => "BillyGrande/mqtt-lens",
      "repository_owner" => "BillyGrande",
      "actor" => "BillyGrande",
      "triggering_actor" => "BillyGrande",
      "server_url" => "https://github.com",
      "workflow" => "Publish",
      "run_id" => "1",
      "run_number" => "1",
      "run_attempt" => "1",
      "job" => job,
      "token" => @token
    }
  end

  defp github_env(sim, job) do
    for {key, value} <- github(sim, job),
        key != "token",
        into: %{"CI" => "true", "SIM_JOB" => job} do
      {"GITHUB_" <> String.upcase(key), value}
    end
  end

  defp put_vars(state, nil), do: state

  defp put_vars(state, vars) do
    vars = Map.new(vars, fn {key, value} -> {key, eval(value, state.context)} end)
    vars = Map.merge(state.vars, vars)
    %{state | vars: vars, context: Map.put(state.context, "env", vars)}
  end

  defp refuse_not_simulated!(map) do
    for key <- @not_simulated, Map.has_key?(map, key), do: raise("#{key} is not simulated")
  end

  # --- expressions: only a context path --------------------------------------------------------

  defp eval(value, context) when is_binary(value) do
    Regex.replace(~r/\$\{\{\s*(.*?)\s*\}\}/s, value, fn _, path ->
      if path =~ ~r/\A[A-Za-z_][\w-]*(\.[A-Za-z_][\w-]*)+\z/ do
        path |> String.split(".") |> lookup(context, path)
      else
        raise "this expression is not simulated: #{path}"
      end
    end)
  end

  defp eval(value, _context), do: to_string(value)

  # GitHub gives an empty text for a name that does not exist. An unknown context name or
  # "github" key is an error here.
  defp lookup([top | rest], context, path) do
    if not Map.has_key?(context, top), do: raise("unknown context: #{path}")

    case get_in(context, [top | rest]) do
      nil when top in ["github", "runner"] -> raise "this value is not simulated: #{path}"
      nil -> ""
      text when is_binary(text) -> text
    end
  end

  # --- steps ---------------------------------------------------------------------------------

  defp run_step({step, index}, state) do
    refuse_not_simulated!(step)
    # The step env is only for this step.
    local = put_vars(state, step["env"])

    {out, code, outputs, vars} =
      if step["run"], do: run_bash(step, index, local), else: run_action(step, local)

    state = put_vars(%{state | out: state.out <> out}, vars)

    state =
      if step["id"],
        do: put_in(state, [:context, "steps", step["id"]], %{"outputs" => outputs}),
        else: state

    failed = %{step: step, index: index, out: out}
    if code == 0, do: {:cont, state}, else: {:halt, %{state | status: :failure, failed: failed}}
  end

  defp run_bash(step, index, state) do
    files =
      for name <- ["GITHUB_OUTPUT", "GITHUB_ENV", "GITHUB_STEP_SUMMARY"], into: %{} do
        path = Path.join(state.dir, "#{name}-#{index}")
        File.write!(path, "")
        {name, path}
      end

    script = Path.join(state.dir, "step-#{index}.sh")
    File.write!(script, eval(step["run"], state.context) <> "\n")

    shell =
      case step["shell"] do
        nil -> ["bash", "-e"]
        "bash" -> ["bash", "--noprofile", "--norc", "-eo", "pipefail"]
        other -> raise "this shell is not simulated: #{other}"
      end

    env = state.env |> Map.merge(state.vars) |> Map.merge(files)
    {out, code} = bash(shell ++ [script], state.work, env)
    {out, code, read_pairs(files["GITHUB_OUTPUT"]), read_pairs(files["GITHUB_ENV"])}
  end

  # The file format of GITHUB_OUTPUT and GITHUB_ENV: name=value or name<<END.
  defp read_pairs(path), do: path |> File.read!() |> String.split("\n") |> pairs(%{})

  defp pairs([], acc), do: acc
  defp pairs(["" | rest], acc), do: pairs(rest, acc)

  defp pairs([line | rest], acc) do
    case Regex.run(~r/\A([\w-]+)(=|<<)(.*)\z/, line) do
      [_, name, "=", value] ->
        pairs(rest, Map.put(acc, name, value))

      [_, name, "<<", stop] ->
        {value, [_ | rest]} = Enum.split_while(rest, &(&1 != stop))
        pairs(rest, Map.put(acc, name, Enum.join(value, "\n")))

      nil ->
        raise "wrong line in #{inspect(line)}"
    end
  end

  # --- actions ------------------------------------------------------------------------------

  defp run_action(%{"uses" => uses} = step, state) do
    with_map = Map.new(step["with"] || %{}, fn {k, v} -> {k, eval(v, state.context)} end)
    {out, code, outputs} = action(uses |> String.split("@") |> hd(), with_map, state)
    {out, code, outputs, %{}}
  end

  defp action("actions/checkout", with_map, state) do
    %{origin: origin, sha: sha, tag: tag} = state.sim
    ref = with_map["ref"] || ""

    if ref not in ["", sha, tag, "refs/tags/" <> tag] or with_map["path"],
      do: raise("this checkout is not simulated: #{inspect(with_map)}")

    fetch =
      case with_map["fetch-depth"] || "1" do
        "0" -> ["+refs/heads/*:refs/remotes/origin/*", "+refs/tags/*:refs/tags/*"]
        depth -> ["--depth=#{depth}", "+#{sha}:refs/tags/#{tag}"]
      end

    {options, refspecs} = Enum.split_with(fetch, &String.starts_with?(&1, "--"))
    git!(state.work, ["init", "-q", "-b", "sim"])
    git!(state.work, ["remote", "add", "origin", origin])
    git!(state.work, ["fetch", "-q", "--no-tags"] ++ options ++ ["origin" | refspecs])
    git!(state.work, ["checkout", "-q", "--force", "refs/tags/" <> tag])
    {"", 0, %{"ref" => "refs/tags/" <> tag, "commit" => sha}}
  end

  defp action("docker/login-action", with_map, state) do
    if with_map["registry"] == "ghcr.io" and with_map["password"] == @token and
         (with_map["username"] || "") != "" do
      File.write!(Path.join(state.env["HOME"], ".sim-login"), "")
      {"", 0, %{}}
    else
      {"login: not ghcr.io, no user name or not GITHUB_TOKEN\n", 1, %{}}
    end
  end

  defp action("docker/build-push-action", with_map, state) do
    push? =
      with_map["push"] == "true" or (with_map["outputs"] || "") =~ ~r/push=true|type=registry/

    login? = File.exists?(Path.join(state.env["HOME"], ".sim-login"))

    build = %{
      "load" => with_map["load"] == "true",
      "platforms" => list(with_map["platforms"]),
      "tags" => list(with_map["tags"]),
      "with" => with_map
    }

    log(state, if(push?, do: "image-push", else: "image-build"), JSON.encode!(build))

    cond do
      push? and not login? ->
        {"push: denied\n", 1, %{}}

      push? ->
        File.write!(Path.join(state.env["SIM_STATE"], "image"), "")
        {"", 0, %{"digest" => @image_digest, "imageid" => @image_digest, "metadata" => "{}"}}

      true ->
        {"", 0, %{"digest" => @local_digest, "imageid" => @local_digest, "metadata" => "{}"}}
    end
  end

  defp action("sigstore/cosign-installer", _with_map, state) do
    File.write!(Path.join(state.env["HOME"], ".sim-cosign"), "")
    {"", 0, %{}}
  end

  defp action(name, _with_map, _state)
       when name in [
              "docker/setup-qemu-action",
              "docker/setup-buildx-action",
              "anchore/sbom-action",
              "actions/upload-artifact"
            ],
       do: {"", 0, %{}}

  defp action(name, _with_map, _state), do: raise("this action is not simulated: #{name}")

  defp list(nil), do: []
  defp list(text), do: String.split(text, ~r/[\n,]/, trim: true) |> Enum.map(&String.trim/1)

  defp log(state, kind, data) do
    File.write!(state.env["SIM_LOG"], "#{state.env["SIM_JOB"]}\t#{kind}\t#{data}\n", [:append])
  end
end

defmodule MqttLens.PublishWorkflowTest do
  # Contract of .github/workflows/publish.yml and scripts/ci/publish-chart.sh (ml-40j.2).
  # Spec: architecture/supply-chain.md, process/environments-release-maintain.md,
  # decisions/0006-public-repo.md.
  #
  # This file never contacts a registry. It runs the workflow in a small simulator
  # (module Sim above): each "run" step runs with bash, each "uses" step is simulated, and
  # docker, helm and cosign are fake commands that write to a log. Only the local helm
  # commands (lint, package, template) run the real helm. The real helm must be on PATH
  # (the runner ubuntu-24.04 has it). No command reads a kubeconfig.
  #
  # Contract of publish.yml, so that the simulator can run it:
  #   - Actions: only checkout, setup-qemu, setup-buildx, build-push, login, sbom,
  #     upload-artifact and cosign-installer. All pushes of the image go through
  #     docker/build-push-action, with "sbom" and "provenance" set on the push.
  #   - The images that these actions start are pinned by digest (ml-40j.8, @started_images
  #     below). The text has the digest itself, not an expression:
  #       setup-qemu    image: tonistiigi/binfmt@sha256:..., and cache-image: false
  #       setup-buildx  driver-opts: image=moby/buildkit@sha256:...
  #       build-push    sbom: generator=docker/buildkit-syft-scanner@sha256:...
  #     "docker.io/" before the name and a tag before "@" are permitted. The two setup
  #     actions run before the first build of the job.
  #   - The local amd64 build has "load: true". Its tag is the argument of
  #     scripts/ci/image-check.sh.
  #   - An expression is only a context path, for example ${{ github.ref_name }},
  #     ${{ steps.x.outputs.y }} or ${{ needs.x.outputs.y }}. No function, no operator.
  #   - No "if", "continue-on-error", "strategy", "defaults", "container", "services" and
  #     "working-directory", and no job with "uses". A step that fails stops the job.
  #   - The check for an existing version uses docker ("docker buildx imagetools inspect" or
  #     "docker manifest inspect") or helm ("helm show chart" or "helm pull"), after the
  #     login to ghcr.io (a new package in GHCR is private). Only the answer "not found" or
  #     "manifest unknown" means that the version is free. Each other error stops the
  #     workflow. curl, gh, crane, skopeo and oras are not simulated.
  #   - The chart job runs scripts/ci/publish-chart.sh.
  #   - One separate "run" step compares the tag with mix.exs (ml-40j.5). It is the only step
  #     with the text "mix.exs" in its script. It runs in the job that pushes the image, after
  #     the check of the tag and before each action but checkout.
  #       - It compares the X.Y.Z part of the tag with the version of mix.exs in the checkout.
  #       - The version line is a line of its own: version: "X.Y.Z", with only white space
  #         before it. After the closing quote only a comma and white space are necessary.
  #         No line, more than one line, or another value or expression: the step stops.
  #       - Each message starts with "publish: " on its own line. If the versions are
  #         different, the message has the two versions. If the version cannot be read, the
  #         message has "mix.exs".
  #       - No secret and no token. mix, elixir, iex, erl and escript stop with an error.
  #
  # Contract of the script:
  #   scripts/ci/publish-chart.sh [--dry-run] [--out DIR] VERSION IMAGE_DIGEST
  #     VERSION       X.Y.Z or X.Y.Z-<pre-release> (semver 2.0, no "v", no build metadata)
  #     IMAGE_DIGEST  sha256:<64 lower-case hex characters>
  #     --out DIR     keeps the package DIR/mqtt-lens-<VERSION>.tgz
  #     --dry-run     does all steps but the push
  #   The chart is deploy/helm/mqtt-lens of the repository. The script changes only a copy
  #   that is not in the repository tree: version, appVersion and image.digest. Then it runs
  #   helm lint, helm package and "helm push <package> oci://ghcr.io/billygrande/charts".
  #   Bad arguments: exit not 0, no package and no push.
  #   The script must work with a chart that has no example values (the fixture here). The
  #   real chart (ml-627.2) can need example values for helm lint.
  use ExUnit.Case, async: true

  alias MqttLens.PublishWorkflowTest.Sim

  @root Path.expand("../..", __DIR__)
  @workflow ".github/workflows/publish.yml"
  @script "scripts/ci/publish-chart.sh"

  @image "ghcr.io/billygrande/mqtt-lens"
  @chart "ghcr.io/billygrande/charts/mqtt-lens"
  @image_digest "sha256:" <> String.duplicate("a", 64)
  @chart_digest "sha256:" <> String.duplicate("b", 64)

  @simulated [
    "actions/checkout",
    "docker/setup-qemu-action",
    "docker/setup-buildx-action",
    "docker/build-push-action",
    "docker/login-action",
    "anchore/sbom-action",
    "actions/upload-artifact",
    "sigstore/cosign-installer"
  ]

  # The images that the actions start in the job that signs. A new digest needs a change here.
  @started_images %{
    "tonistiigi/binfmt" =>
      "sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0",
    "moby/buildkit" => "sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c",
    "docker/buildkit-syft-scanner" =>
      "sha256:a190379321cf51fba8c284a1834555b55e7bf58d577d574db23370461defc430"
  }

  # git accepts each of these names for a tag.
  @bad_tags [
    "v1.2",
    "1.2.3",
    "latest",
    "v1.2.3.4",
    "v01.2.3",
    "v1.2.3-",
    "v1.2.3-01",
    "v1.2.3-rc_1",
    "v1.2.3+build.1",
    "v1.2.3-rc.1+build.1",
    "v1.2.3-$(touch${IFS}pwned)",
    "v1.2.3-a;touch${IFS}pwned"
  ]

  setup do
    dir = Path.join(System.tmp_dir!(), "publish-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  # --- helpers -----------------------------------------------------------------------

  defp read!(path) do
    full = Path.join(@root, path)
    assert File.regular?(full), "#{path} does not exist"
    File.read!(full)
  end

  defp workflow, do: @workflow |> read!() |> Sim.yaml!()
  defp jobs, do: workflow()["jobs"]
  defp steps, do: Enum.flat_map(jobs(), fn {_id, job} -> job["steps"] || [] end)

  # The workflow text with no comments.
  defp text do
    @workflow
    |> read!()
    |> String.replace(~r/^[ \t]*#.*$/m, "")
    |> String.replace(~r/[ \t]+#.*$/m, "")
  end

  defp action_refs(steps) do
    for %{"uses" => uses} <- steps do
      case String.split(uses, "@") do
        [name, ref] -> {name, ref}
        _ -> flunk("this action has no pin: #{uses}")
      end
    end
  end

  # --- the images that the actions start ---

  defp image_problems(jobs) do
    for {id, job} <- jobs, problem <- job_image_problems(job["steps"] || []) do
      "job #{id}: #{problem}"
    end
  end

  defp job_image_problems(steps) do
    names = Enum.map(steps, &action_name/1)
    before_build = Enum.take_while(names, &(&1 != "docker/build-push-action"))

    missing =
      for name <- ["docker/setup-qemu-action", "docker/setup-buildx-action"],
          before_build != names and name not in before_build,
          do: "#{name} does not run before the first build"

    missing ++ Enum.flat_map(steps, &step_image_problems(action_name(&1), &1))
  end

  defp action_name(step), do: (step["uses"] || "") |> String.split("@") |> hd()

  defp step_image_problems("docker/setup-qemu-action", step) do
    with_map = step["with"] || %{}

    problems([
      {pinned?(with_map["image"], "tonistiigi/binfmt"), "the QEMU image is not pinned"},
      # The default is true: then the image can come from the Actions cache.
      {to_string(with_map["cache-image"]) == "false", "cache-image is not false"}
    ])
  end

  defp step_image_problems("docker/setup-buildx-action", step) do
    with_map = step["with"] || %{}
    options = String.split(with_map["driver-opts"] || "", ~r/[\n,]/, trim: true)
    images = for option <- options, "image=" <> image <- [String.trim(option)], do: image

    problems([
      {match?([_], images) and pinned?(hd(images), "moby/buildkit"),
       "the BuildKit image is not pinned"},
      {(with_map["driver"] || "docker-container") == "docker-container", "another driver"},
      {not Map.has_key?(with_map, "append") and not Map.has_key?(with_map, "endpoint"),
       "another builder node"}
    ])
  end

  defp step_image_problems("docker/build-push-action", step) do
    with_map = step["with"] || %{}
    sbom = to_string(with_map["sbom"])
    no_push? = to_string(with_map["push"]) != "true" and not Map.has_key?(with_map, "outputs")

    problems([
      {pinned_generator?(sbom) or (no_push? and sbom in ["", "false"]),
       "the SBOM generator is not pinned"},
      {not Map.has_key?(with_map, "attests"), "attests can start another generator"},
      {not Map.has_key?(with_map, "builder"), "another builder"}
    ])
  end

  defp step_image_problems(_name, step) do
    other = ~r/\bbuildx\s+(create|use)\b|\bdocker\s+(container\s+)?run\b/
    problems([{not ((step["run"] || "") =~ other), "a run step starts an image or a builder"}])
  end

  defp problems(checks), do: for({ok?, text} <- checks, not ok?, do: text)

  defp pinned_generator?("generator=" <> image),
    do: pinned?(image, "docker/buildkit-syft-scanner")

  defp pinned_generator?(_sbom), do: false

  defp pinned?(image, name) do
    digest = Map.fetch!(@started_images, name)
    to_string(image) =~ ~r/\A(docker\.io\/)?#{Regex.escape(name)}(:[\w.-]+)?@#{digest}\z/
  end

  defp publish(dir, tag, opts \\ []) do
    # Both files must be there, so that a refusal does not come from a missing script.
    script = read!(@script)
    Sim.run(dir, workflow(), [tag: tag, script: script] ++ opts)
  end

  defp pushes(result), do: Sim.events(result, "image-push")
  defp chart_pushes(result), do: Sim.events(result, "chart-push")
  defp signed(result), do: result |> Sim.events("sign") |> Enum.map(& &1.data)

  defp assert_released(result, version) do
    assert Enum.all?(result.jobs, fn {_, status} -> status == :success end),
           "a job did not pass: #{inspect(result.jobs)}\n#{result.out}"

    assert [push] = pushes(result)
    assert Sim.json(push)["tags"] == ["#{@image}:#{version}"]
    assert [chart] = chart_pushes(result)
    assert chart.data == "#{@chart}:#{version}"
  end

  # The good tag v1.2.3 on main passes with the same workflow, so the refusal comes from the
  # changed condition.
  defp assert_refused(dir, tag, opts) do
    good = publish(Path.join(dir, "good"), "v1.2.3")
    assert_released(good, "1.2.3")

    result = publish(Path.join(dir, "bad"), tag, opts)
    assert_stopped(result)
    result
  end

  defp assert_stopped(result) do
    assert :failure in Map.values(result.jobs), "no job failed: #{result.out}"
    assert pushes(result) == [], "the image was pushed: #{result.out}"
    assert chart_pushes(result) == [], "the chart was pushed: #{result.out}"
    assert signed(result) == []
  end

  defp fixture_files do
    Sim.fixture() |> Map.keys() |> Enum.map(&("mqtt-lens/" <> &1)) |> Enum.sort()
  end

  defp index(result, kind, fun \\ fn _ -> true end) do
    Enum.find_index(result.events, &(&1.kind == kind and fun.(&1))) ||
      flunk("no event #{kind}: #{inspect(result.events)}")
  end

  # --- the simulator itself ------------------------------------------------------------

  describe "the simulator" do
    # A toy workflow, not a release workflow: it shows that the simulator can fail and pass.
    defp toy(steps, extra_jobs \\ %{}) do
      %{"jobs" => Map.merge(%{"toy" => %{"steps" => steps}}, extra_jobs)}
    end

    defp login do
      %{"uses" => "docker/login-action@x", "with" => login_with("${{ secrets.GITHUB_TOKEN }}")}
    end

    defp login_with(password) do
      %{"registry" => "ghcr.io", "username" => "${{ github.actor }}", "password" => password}
    end

    defp toy_run(dir, steps, opts \\ []) do
      Sim.run(dir, toy(steps), Keyword.put_new(opts, :tag, "v1.2.3"))
    end

    test "gives outputs to later steps and jobs, and skips a job after a failure", %{dir: dir} do
      jobs = %{
        "next" => %{
          "needs" => "toy",
          "steps" => [
            %{
              "run" => ~s(test "$V" = "x-v1.2.3"),
              "env" => %{"V" => "${{ needs.toy.outputs.v }}"}
            },
            %{"run" => "false\necho never"}
          ]
        },
        "last" => %{"needs" => ["next"], "steps" => [%{"run" => "echo never"}]}
      }

      steps = [
        %{"id" => "a", "run" => ~s(echo "v=x-$GITHUB_REF_NAME" >> "$GITHUB_OUTPUT")},
        %{"run" => ~s(echo "W=1" >> "$GITHUB_ENV")},
        %{
          "run" => ~s(test "$W" = 1; test "$V" = "x-v1.2.3"),
          "env" => %{"V" => "${{ steps.a.outputs.v }}"}
        }
      ]

      workflow =
        put_in(toy(steps, jobs), ["jobs", "toy", "outputs"], %{"v" => "${{ steps.a.outputs.v }}"})

      result = Sim.run(dir, workflow, tag: "v1.2.3")

      assert result.jobs == %{"toy" => :success, "next" => :failure, "last" => :skipped}
      refute result.out =~ "never"
    end

    test "shows the step that failed, and gives mix.exs but no Elixir", %{dir: dir} do
      checkout = %{"uses" => "actions/checkout@x"}
      read = %{"run" => "cat mix.exs"}
      stop = %{"name" => "stop", "run" => "echo one\nexit 3"}

      result = toy_run(Path.join(dir, "a"), [checkout, read, stop, read])
      assert [%{job: "toy", step: ^stop, index: 2, out: "one\n"}] = result.failures
      assert result.out =~ ~s(version: "1.2.3",)

      good = toy_run(Path.join(dir, "b"), [checkout, read], mix: "other\n")
      assert {good.failures, good.out} == {[], "other\n"}

      none = toy_run(Path.join(dir, "c"), [checkout, read], mix: nil)
      assert [%{index: 1}] = none.failures

      for {name, n} <- Enum.with_index(["mix", "elixir", "iex", "erl", "escript"]) do
        result = toy_run(Path.join(dir, "d#{n}"), [%{"run" => "#{name} --version"}])
        assert [%{out: out}] = result.failures
        assert out =~ "#{name} is not simulated"
      end
    end

    test "gives the history of main only with fetch-depth: 0", %{dir: dir} do
      check = %{"run" => "git rev-parse --verify refs/remotes/origin/main"}
      full = %{"uses" => "actions/checkout@x", "with" => %{"fetch-depth" => 0}}
      shallow = %{"uses" => "actions/checkout@x"}

      assert toy_run(Path.join(dir, "a"), [full, check]).jobs["toy"] == :success
      assert toy_run(Path.join(dir, "b"), [shallow, check]).jobs["toy"] == :failure

      assert toy_run(Path.join(dir, "c"), [shallow, %{"run" => "test -d deploy"}]).jobs["toy"] ==
               :success
    end

    test "answers a registry question as docker and helm do", %{dir: dir} do
      docker = "docker buildx imagetools inspect #{@image}:1.2.3"
      manifest = "docker manifest inspect #{@image}:1.2.3"
      helm = "helm show chart oci://#{@chart} --version 1.2.3"

      for {cmd, n} <- Enum.with_index([docker, manifest, helm]),
          {state, text} <- [
            {"absent", ~r/not found|manifest unknown/},
            {"timeout", ~r/i\/o timeout/},
            {"503", ~r/503/}
          ] do
        opts = [image: state, chart: state]
        result = toy_run(Path.join(dir, "#{n}#{state}"), [login(), %{"run" => cmd}], opts)
        assert result.jobs["toy"] == :failure
        assert result.out =~ text
      end

      for {cmd, n} <- Enum.with_index([docker, manifest, helm]) do
        opts = [image: "present", chart: "present"]

        assert toy_run(Path.join(dir, "p#{n}"), [login(), %{"run" => cmd}], opts).jobs["toy"] ==
                 :success

        denied = toy_run(Path.join(dir, "d#{n}"), [%{"run" => cmd}], opts)
        assert denied.jobs["toy"] == :failure
        assert denied.out =~ "denied"
      end
    end

    test "records the pushes and the signatures", %{dir: dir} do
      push = %{
        "id" => "b",
        "uses" => "docker/build-push-action@x",
        "with" => %{
          "push" => true,
          "tags" => "one:1\ntwo:2",
          "platforms" => "linux/amd64,linux/arm64"
        }
      }

      sign = %{
        "run" => ~s(cosign sign --yes "ghcr.io/x/y@$D"),
        "env" => %{"D" => "${{ steps.b.outputs.digest }}"}
      }

      cosign = %{"uses" => "sigstore/cosign-installer@x"}
      result = toy_run(Path.join(dir, "a"), [login(), push, cosign, sign])
      assert result.jobs["toy"] == :success, result.out
      assert [event] = pushes(result)
      assert Sim.json(event)["tags"] == ["one:1", "two:2"]
      assert signed(result) == ["ghcr.io/x/y@#{@image_digest}"]

      # No login: the push fails. No installer: cosign is not there.
      assert toy_run(Path.join(dir, "b"), [push]).jobs["toy"] == :failure
      assert toy_run(Path.join(dir, "c"), [login(), push, sign]).jobs["toy"] == :failure
    end

    test "the fixture chart is good, and the real helm makes the package", %{dir: dir} do
      run = """
      helm lint --strict deploy/helm/mqtt-lens
      helm package deploy/helm/mqtt-lens --version 1.2.3 --app-version 1.2.3 -d "$RUNNER_TEMP"
      helm push "$RUNNER_TEMP/mqtt-lens-1.2.3.tgz" oci://ghcr.io/billygrande/charts
      """

      result = toy_run(dir, [%{"uses" => "actions/checkout@x"}, login(), %{"run" => run}])
      assert result.jobs["toy"] == :success, result.out
      assert [%{data: "#{@chart}:1.2.3"}] = chart_pushes(result)
      assert result.out =~ "Digest: #{@chart_digest}"
      assert Sim.package(result.pushed_chart).chart["version"] == "1.2.3"
    end

    test "reads the tag patterns as GitHub does" do
      assert Sim.tag_match?(["v*"], "v1.2.3-a")
      refute Sim.tag_match?(["v*"], "v1/a")
      assert Sim.tag_match?(["v**"], "v1/a")
      assert Sim.tag_match?(["v[0-9]+.x"], "v12.x")
      refute Sim.tag_match?(["v[0-9]+.x"], "v12ax")
      refute Sim.tag_match?(["v*", "!v1*"], "v12")
    end

    test "can use each bad tag of the tests below", %{dir: dir} do
      for {tag, n} <- Enum.with_index(@bad_tags) do
        run = %{"run" => ~s(test "$GITHUB_REF_NAME" = "$T"), "env" => %{"T" => tag}}
        steps = [%{"uses" => "actions/checkout@x", "with" => %{"fetch-depth" => 0}}, run]
        assert toy_run(Path.join(dir, "#{n}"), steps, tag: tag).jobs["toy"] == :success
      end
    end

    test "runs a script, and shows its package and its changes of the repository", %{dir: dir} do
      package = """
      #!/usr/bin/env bash
      helm package deploy/helm/mqtt-lens -d "$1"
      """

      out = Path.join(dir, "out")
      result = Sim.script(Path.join(dir, "a"), package, [out])
      assert {result.code, result.status} == {0, ""}, result.out

      package = Sim.package(Path.join(out, "mqtt-lens-0.0.0.tgz"))
      assert package.files == fixture_files()
      assert package.chart == Sim.yaml!(Sim.fixture()["Chart.yaml"])
      assert package.values == Sim.yaml!(Sim.fixture()["values.yaml"])

      dirty = "#!/usr/bin/env bash\necho x >> deploy/helm/mqtt-lens/values.yaml\nexit 3\n"
      result = Sim.script(Path.join(dir, "b"), dirty, [])
      assert result.code == 3
      assert result.status =~ "values.yaml"
    end
  end

  # --- criterion 1 -----------------------------------------------------------------------

  describe "the trigger" do
    test "is only a push of a tag" do
      on = workflow()["on"]
      assert is_map(on), "\"on\" is not a map with push.tags: #{inspect(on)}"
      assert Map.keys(on) == ["push"]
      assert is_map(on["push"])
      assert Map.keys(on["push"]) == ["tags"]
    end

    test "accepts only version tags" do
      patterns = List.wrap(workflow()["on"]["push"]["tags"])

      for tag <- ["v0.1.0", "v1.2.3", "v10.20.30", "v1.2.3-rc.1", "v1.2.3-beta"] do
        assert Sim.tag_match?(patterns, tag), "the tag #{tag} does not start the workflow"
      end

      for tag <- ["latest", "v1", "v1.2", "1.2.3", "vnext", "v1.2.3.4", "x-v1.2.3", "chart-1.2.3"] do
        refute Sim.tag_match?(patterns, tag), "the tag #{tag} starts the workflow"
      end
    end
  end

  # --- criterion 2 -----------------------------------------------------------------------

  describe "the check of the tag" do
    for tag <- @bad_tags do
      test "stops before a push for the tag #{tag}", %{dir: dir} do
        result = assert_refused(dir, unquote(tag), [])
        # The comparison with mix.exs must not hide an error in the check of the tag.
        assert [failure] = result.failures
        refute failure.step["run"] =~ "mix.exs"
        assert Path.wildcard(Path.join(dir, "**/pwned")) == [], "the tag name ran as a command"
      end
    end

    test "stops before a push if the commit is not on main", %{dir: dir} do
      # The commit is on the branch evil/origin/main. A text search for "origin/main" in
      # the list of the branches is thus not sufficient.
      assert_refused(dir, "v1.2.3", commit: :side)
    end

    test "stops if a tag with the name origin/main hides the branch main", %{dir: dir} do
      # git reads "origin/main" as refs/tags/origin/main before refs/remotes/origin/main.
      assert_refused(dir, "v1.2.3", commit: :side, extra_tag: "origin/main")
    end

    test "accepts an older commit of main", %{dir: dir} do
      assert_released(publish(dir, "v1.2.3", commit: :old), "1.2.3")
    end
  end

  # --- ml-40j.5: the version in mix.exs --------------------------------------------------------

  describe "the version in mix.exs" do
    defp version_steps do
      for {id, job} <- jobs(),
          {%{"run" => run} = step, index} <- Enum.with_index(job["steps"] || []),
          run =~ "mix.exs",
          do: %{job: id, step: step, index: index}
    end

    defp version_step do
      case version_steps() do
        [one] -> one
        other -> flunk("not one step of publish.yml reads mix.exs, but #{length(other)}")
      end
    end

    defp version_line(version), do: Sim.mix_exs(~s(      version: "#{version}",))

    # The step of the comparison stops the workflow, before a build and before a push.
    # Gives the output of this step.
    defp assert_version_stop(dir, tag, mix, opts \\ []) do
      result = publish(dir, tag, [mix: mix] ++ opts)
      assert_stopped(result)
      assert Sim.events(result, "image-build") == [], "an image was built"

      %{job: job, index: index} = version_step()
      assert [failure] = result.failures

      assert {failure.job, failure.index} == {job, index},
             "another step stopped the workflow: #{inspect(failure)}"

      assert failure.out =~ ~r/^publish: /m, "no clear message: #{inspect(failure.out)}"
      failure.out
    end

    defp assert_names(out, version) do
      assert out =~ ~r/(?<![\d.])#{Regex.escape(version)}(?!\d|\.\d)/,
             "the message does not name #{version}: #{out}"
    end

    test "is read by one step, after the check of the tag and before the other actions" do
      %{job: id, index: index} = version_step()
      steps = jobs()[id]["steps"]
      {before, [_ | rest]} = Enum.split(steps, index)

      assert Enum.any?(rest, &(action_name(&1) == "docker/build-push-action"))
      assert Enum.any?(before, &(&1["id"] == "tag")), "the check of the tag is not before"
      actions = for %{"uses" => _} = step <- before, do: action_name(step)
      assert actions == ["actions/checkout"]
    end

    test "is read with no secret and no token" do
      %{step: step} = version_step()
      refute inspect(step) =~ ~r/secrets|token/i
    end

    for {tag, version} <- [
          {"v0.1.0", "0.1.0"},
          {"v0.1.0-rc.2", "0.1.0"},
          # The pre-release part can have "-" and a second version.
          {"v0.1.0-rc-1.x-2", "0.1.0"},
          {"v0.1.0-0.2.0", "0.1.0"},
          {"v10.20.30", "10.20.30"}
        ] do
      test "#{version} agrees with the tag #{tag}", %{dir: dir} do
        assert version_step()
        "v" <> full = unquote(tag)
        assert_released(publish(dir, unquote(tag), mix: version_line(unquote(version))), full)
      end
    end

    for {tag, core, version} <- [
          {"v0.2.0", "0.2.0", "0.1.0"},
          {"v0.1.1-rc.1", "0.1.1", "0.1.0"},
          # The pre-release part is not the version.
          {"v0.1.1-0.1.0", "0.1.1", "0.1.0"},
          # One version is a part of the other version.
          {"v10.1.0", "10.1.0", "0.1.0"},
          {"v0.1.0", "0.1.0", "0.1.01"},
          {"v0.1.0", "0.1.0", "0.1.10"},
          {"v0.1.10", "0.1.10", "0.1.1"},
          # A dot is not a pattern for one character.
          {"v0.110.0", "0.110.0", "0.1.0"}
        ] do
      test "#{version} stops the tag #{tag}", %{dir: dir} do
        out = assert_version_stop(dir, unquote(tag), version_line(unquote(version)))

        # 0.1.01 is not X.Y.Z, so the step can stop before the comparison.
        if unquote(version) != "0.1.01" do
          assert_names(out, unquote(core))
          assert_names(out, unquote(version))
        end
      end
    end

    test "is compared with the tag of the event, not with another tag of the commit",
         %{dir: dir} do
      out = assert_version_stop(dir, "v1.2.4", version_line("1.2.3"), extra_tag: "v1.2.3")
      assert_names(out, "1.2.4")
      assert_names(out, "1.2.3")
    end

    # The tag is always v1.2.3. The text 1.2.3 is in most of the files, so that a step that
    # only looks for the text of the tag passes and the test fails.
    for {name, line} <- [
          {"no version line", ""},
          {"an attribute", "      version: @version,"},
          {"only a comment", ~s(      # version: "1.2.3",\n      version: @version,)},
          {"only another key", ~s(      min_version: "1.2.3",)},
          {"two equal lines", ~s(      version: "1.2.3",\n      version: "1.2.3",)},
          {"two lines, the first is equal", ~s(      version: "1.2.3",\n      version: "1.2.4",)},
          {"two lines, the last is equal", ~s(      version: "1.2.4",\n      version: "1.2.3",)},
          {"an empty version", ~s(      version: "",)},
          {"a version with two numbers", ~s(      version: "1.2",)},
          {"a version with four numbers", ~s(      version: "1.2.3.4",)},
          {"a pre-release version", ~s(      version: "1.2.3-dev",)},
          {"a version with a v", ~s(      version: "v1.2.3",)},
          {"a version with a space", ~s(      version: "1.2.3 ",)},
          {"a longer expression", ~s{      version: "1.2.3" <> suffix(),}},
          {"a command", ~s|      version: "$(touch pwned)1.2.3",|},
          {"a command with backticks", ~s|      version: "`touch pwned`1.2.3",|}
        ] do
      test "stops if mix.exs has #{name}", %{dir: dir} do
        out = assert_version_stop(dir, "v1.2.3", Sim.mix_exs(unquote(line)))
        assert out =~ ~r/^publish: .*mix\.exs/m, "the message does not name mix.exs: #{out}"
        assert Path.wildcard(Path.join(dir, "**/pwned")) == [], "mix.exs ran as a command"
      end
    end

    test "stops if mix.exs is not there or is empty", %{dir: dir} do
      for {mix, n} <- Enum.with_index([nil, ""]) do
        out = assert_version_stop(Path.join(dir, "#{n}"), "v1.2.3", mix)
        assert out =~ ~r/^publish: .*mix\.exs/m, "the message does not name mix.exs: #{out}"
      end
    end

    test "a comment with the version of the tag does not hide another version", %{dir: dir} do
      mix = Sim.mix_exs(~s(      # version: "1.2.3",\n      version: "1.2.4",))
      assert_version_stop(dir, "v1.2.3", mix)
    end

    test "is found in the real mix.exs of the repository", %{dir: dir} do
      assert version_step()
      mix = read!("mix.exs")
      version = Mix.Project.config()[:version]
      [x, y, z] = version |> String.split(".") |> Enum.map(&String.to_integer/1)
      next = "#{x}.#{y}.#{z + 1}"

      assert_released(publish(Path.join(dir, "good"), "v" <> version, mix: mix), version)

      out = assert_version_stop(Path.join(dir, "bad"), "v" <> next, mix)
      assert_names(out, version)
      assert_names(out, next)
    end
  end

  # --- criteria 3 and 4 --------------------------------------------------------------------

  describe "the image" do
    test "is pushed one time, for amd64 and arm64, with only the version tag", %{dir: dir} do
      result = publish(dir, "v1.2.3")
      assert_released(result, "1.2.3")
      assert [push] = pushes(result)
      assert Enum.sort(Sim.json(push)["platforms"]) == ["linux/amd64", "linux/arm64"]
      assert Sim.events(result, "docker-push") == [], "docker pushes outside build-push-action"
    end

    test "has the full pre-release version as its tag", %{dir: dir} do
      assert_released(publish(dir, "v1.2.3-rc.1"), "1.2.3-rc.1")
    end

    test "has SBOM and provenance attestations", %{dir: dir} do
      assert [push] = pushes(publish(dir, "v1.2.3"))
      with_map = Sim.json(push)["with"]

      assert pinned_generator?(with_map["sbom"] || ""),
             "sbom has no pinned generator on the push: #{inspect(with_map)}"

      assert (with_map["provenance"] || "") =~
               ~r/\A(true|mode=(max|min)|.*\bmode=(max|min)\b.*)\z/,
             "provenance is not set on the push: #{inspect(with_map)}"
    end

    test "is checked with image-check.sh on amd64 before the first push", %{dir: dir} do
      result = publish(dir, "v1.2.3")
      check = index(result, "image-check")
      arg = Enum.at(result.events, check).data

      build =
        index(result, "image-build", fn event ->
          build = Sim.json(event)
          build["load"] and build["platforms"] == ["linux/amd64"] and arg in build["tags"]
        end)

      assert build < check
      assert check < index(result, "image-push")
    end

    test "is not pushed if image-check.sh fails", %{dir: dir} do
      assert_refused(dir, "v1.2.3", image_check: 1)
    end
  end

  # --- criterion 5 -------------------------------------------------------------------------

  describe "the signatures" do
    test "are on the digests of the pushed image and the pushed chart", %{dir: dir} do
      result = publish(dir, "v1.2.3")
      assert_released(result, "1.2.3")

      image = "#{@image}@#{@image_digest}"
      chart = "#{@chart}@#{@chart_digest}"
      assert Enum.sort(signed(result)) == Enum.sort([image, chart])

      assert index(result, "image-push") < index(result, "sign", &(&1.data == image))
      assert index(result, "sign", &(&1.data == image)) < index(result, "chart-push")
      assert index(result, "chart-push") < index(result, "sign", &(&1.data == chart))
    end

    test "work when helm writes the digest to stdout", %{dir: dir} do
      result = publish(dir, "v1.2.3", helm_stream: 1)
      assert_released(result, "1.2.3")
      assert "#{@chart}@#{@chart_digest}" in signed(result)
    end

    test "use no key" do
      refute text() =~ ~r/--key\b|COSIGN_(PRIVATE_KEY|PASSWORD|KEY)/
    end

    test "need no secret but GITHUB_TOKEN" do
      rest = String.replace(text(), ~r/\bsecrets\.GITHUB_TOKEN\b/, "")
      refute rest =~ ~r/\bsecrets\b/i
    end
  end

  # --- criterion 6: the chart job --------------------------------------------------------------

  describe "the chart job" do
    test "needs the image job and uses the digest of the pushed image", %{dir: dir} do
      result = publish(dir, "v1.2.3")
      assert_released(result, "1.2.3")
      [image] = pushes(result)
      [chart] = chart_pushes(result)

      assert image.job != chart.job
      assert image.job in List.wrap(jobs()[chart.job]["needs"])

      package = Sim.package(result.pushed_chart)
      assert package.values["image"]["digest"] == @image_digest
      assert package.chart["version"] == "1.2.3"
      assert package.chart["appVersion"] == "1.2.3"
    end

    test "runs publish-chart.sh with no --dry-run" do
      runs = for %{"run" => run} <- steps(), run =~ "publish-chart.sh", do: run
      assert [run] = runs
      refute run =~ "--dry-run"
    end
  end

  # --- criterion 7 ---------------------------------------------------------------------------

  describe "the permissions" do
    test "are contents: read by default" do
      assert workflow()["permissions"] == %{"contents" => "read"}
    end

    test "have write only on the jobs that push or sign", %{dir: dir} do
      result = publish(dir, "v1.2.3")
      assert_released(result, "1.2.3")
      sign_jobs = for event <- Sim.events(result, "sign"), do: event.job
      push_jobs = for event <- pushes(result) ++ chart_pushes(result), do: event.job

      for {id, job} <- jobs() do
        permissions = Map.get(job, "permissions", %{"contents" => "read"})
        assert is_map(permissions), "the job #{id} has the permissions #{inspect(permissions)}"

        assert Map.get(permissions, "contents", "read") == "read"
        assert Map.keys(permissions) -- ["contents", "packages", "id-token"] == []

        assert permissions["packages"] == "write" == id in (push_jobs ++ sign_jobs),
               "packages: write is wrong on the job #{id}"

        assert permissions["id-token"] == "write" == id in sign_jobs,
               "id-token: write is wrong on the job #{id}"
      end
    end
  end

  describe "the actions" do
    test "are only the simulated actions, each with the full SHA" do
      refs = action_refs(steps())
      assert refs != []

      for {name, ref} <- refs do
        assert name in @simulated, "the action #{name} is not in the contract"
        assert ref =~ ~r/\A[0-9a-f]{40}\z/, "#{name} has no full SHA: #{ref}"
      end
    end

    test "have the pins of image.yml and of the task" do
      image_yml = ".github/workflows/image.yml" |> read!() |> Sim.yaml!()
      image_steps = Enum.flat_map(image_yml["jobs"], fn {_, job} -> job["steps"] end)

      pins =
        image_steps
        |> action_refs()
        |> Map.new()
        |> Map.put("sigstore/cosign-installer", "881c63bd87e38389154debd8331404ce7ca8a3ab")
        |> Map.put("docker/login-action", "8aa5831fb8d48d8f76594c7ddde61ae58019f550")

      for {name, ref} <- action_refs(steps()) do
        assert ref == pins[name], "#{name} has another pin than #{pins[name]}: #{ref}"
      end
    end

    test "checkout does not keep the token" do
      checkouts = for %{"uses" => "actions/checkout@" <> _} = step <- steps(), do: step
      assert checkouts != []
      for step <- checkouts, do: assert(step["with"]["persist-credentials"] == false)
    end
  end

  # --- ml-40j.8, criterion 1 -----------------------------------------------------------------

  describe "the images that the actions start" do
    @binfmt "docker.io/tonistiigi/binfmt@" <> @started_images["tonistiigi/binfmt"]
    @buildkit "moby/buildkit:buildx-stable-1@" <> @started_images["moby/buildkit"]
    @scanner "docker/buildkit-syft-scanner@" <> @started_images["docker/buildkit-syft-scanner"]
    @other_digest "sha256:" <> String.duplicate("d", 64)

    # The three steps of a good job. A change is {step, input, value}: nil removes the input.
    defp image_steps(changes \\ []) do
      steps = %{
        qemu: %{"image" => @binfmt, "cache-image" => false},
        buildx: %{"driver-opts" => "network=host\nimage=" <> @buildkit},
        push: %{"push" => true, "tags" => "one:1", "sbom" => "generator=" <> @scanner}
      }

      steps =
        Enum.reduce(changes, steps, fn
          {step, input, nil}, acc -> update_in(acc[step], &Map.delete(&1, input))
          {step, input, value}, acc -> put_in(acc, [step, input], value)
        end)

      [
        %{"uses" => "docker/setup-qemu-action@x", "with" => steps.qemu},
        %{"uses" => "docker/setup-buildx-action@x", "with" => steps.buildx},
        %{"uses" => "docker/build-push-action@x", "with" => steps.push}
      ]
    end

    test "are pinned by digest in publish.yml, and QEMU does not use the cache" do
      assert image_problems(jobs()) == []
    end

    test "are accepted by the check and by the simulator when they are pinned", %{dir: dir} do
      assert image_problems(toy(image_steps())["jobs"]) == []
      result = toy_run(dir, [login() | image_steps()])
      assert result.jobs["toy"] == :success, result.out
      assert [push] = pushes(result)
      assert Sim.json(push)["with"]["sbom"] == "generator=" <> @scanner
    end

    for {name, change} <- [
          {"no QEMU image", {:qemu, "image", nil}},
          {"a QEMU image with only a tag", {:qemu, "image", "tonistiigi/binfmt:latest"}},
          {"another QEMU image", {:qemu, "image", "example/binfmt@" <> @other_digest}},
          {"another QEMU digest", {:qemu, "image", "tonistiigi/binfmt@" <> @other_digest}},
          {"a QEMU image from an expression", {:qemu, "image", "${{ env.BINFMT }}"}},
          {"no cache-image", {:qemu, "cache-image", nil}},
          {"cache-image: true", {:qemu, "cache-image", true}},
          {"no driver-opts", {:buildx, "driver-opts", nil}},
          {"driver-opts with no image", {:buildx, "driver-opts", "network=host"}},
          {"a BuildKit image with only a tag",
           {:buildx, "driver-opts", "image=moby/buildkit:buildx-stable-1"}},
          {"a second BuildKit image",
           {:buildx, "driver-opts", "image=#{@buildkit}\nimage=moby/buildkit:master"}},
          {"the driver docker", {:buildx, "driver", "docker"}},
          {"a second builder node", {:buildx, "append", "- endpoint: tcp://example.com"}},
          {"no SBOM", {:push, "sbom", nil}},
          {"sbom: true", {:push, "sbom", true}},
          {"an SBOM generator with only a tag",
           {:push, "sbom", "generator=docker/buildkit-syft-scanner:stable-1"}},
          {"an SBOM in attests", {:push, "attests", "type=sbom"}},
          {"another builder", {:push, "builder", "default"}}
        ] do
      test "are refused with #{name}" do
        steps = image_steps([unquote(Macro.escape(change))])
        assert [_ | _] = image_problems(toy(steps)["jobs"])
      end
    end

    test "are refused with no setup action before the build, or from a run step" do
      [qemu, buildx, push] = image_steps()
      run = %{"run" => "docker run --rm --privileged tonistiigi/binfmt --install all"}

      for steps <- [[buildx, push], [qemu, push], [push, qemu, buildx], [run, qemu, buildx, push]] do
        assert [_ | _] = image_problems(toy(steps)["jobs"])
      end
    end
  end

  describe "the steps" do
    test "have no expression in a run step" do
      runs = for %{"run" => run} <- steps(), do: run
      assert runs != []
      for run <- runs, do: refute(run =~ "${{", "an expression is in a run step: #{run}")
    end

    test "do not hide a failure and do not depend on a condition" do
      for {id, job} <- jobs(), map <- [job | job["steps"] || []], key <- Sim.not_simulated() do
        refute Map.has_key?(map, key), "#{key} is in the job #{id}"
      end
    end

    test "run on ubuntu-24.04" do
      for {id, job} <- jobs(), do: assert(job["runs-on"] == "ubuntu-24.04", "job #{id}")
    end
  end

  # --- criterion 8 -------------------------------------------------------------------------

  describe "an existing version" do
    test "of the image is not overwritten", %{dir: dir} do
      assert_refused(dir, "v1.2.3", image: "present")
    end

    test "of the chart is not overwritten", %{dir: dir} do
      result = publish(dir, "v1.2.3", chart: "present")
      assert :failure in Map.values(result.jobs), result.out
      assert chart_pushes(result) == []
      refute Enum.any?(signed(result), &String.starts_with?(&1, @chart))
    end

    for state <- ["timeout", "503"] do
      test "of the image: a registry error (#{state}) stops the push", %{dir: dir} do
        assert_refused(dir, "v1.2.3", image: unquote(state))
      end

      test "of the chart: a registry error (#{state}) stops the push", %{dir: dir} do
        result = publish(dir, "v1.2.3", chart: unquote(state))
        assert :failure in Map.values(result.jobs), result.out
        assert chart_pushes(result) == []
      end
    end
  end

  # --- criterion 6: the script ----------------------------------------------------------------

  describe "publish-chart.sh" do
    setup do
      {:ok, script: read!(@script)}
    end

    defp good_args(out), do: ["--out", out, "1.2.3", @image_digest]

    test "is executable" do
      assert Bitwise.band(File.stat!(Path.join(@root, @script)).mode, 0o111) != 0
    end

    test "--dry-run makes the package and does not push", %{dir: dir, script: script} do
      out = Path.join(dir, "out")
      result = Sim.script(dir, script, ["--dry-run" | good_args(out)])
      assert result.code == 0, result.out
      assert chart_pushes(result) == []
      assert File.ls!(out) == ["mqtt-lens-1.2.3.tgz"]
      assert Enum.any?(Sim.events(result, "helm"), &(&1.data =~ ~r/\Alint /))
    end

    test "changes only version, appVersion and image.digest", %{dir: dir, script: script} do
      out = Path.join(dir, "out")
      result = Sim.script(dir, script, ["--dry-run", "--out", out, "1.2.3-rc.1", @image_digest])
      assert result.code == 0, result.out

      package = Sim.package(Path.join(out, "mqtt-lens-1.2.3-rc.1.tgz"))
      chart = Sim.yaml!(Sim.fixture()["Chart.yaml"])
      values = Sim.yaml!(Sim.fixture()["values.yaml"])

      assert package.chart ==
               Map.merge(chart, %{"version" => "1.2.3-rc.1", "appVersion" => "1.2.3-rc.1"})

      assert package.values == put_in(values, ["image", "digest"], @image_digest)

      assert package.files == fixture_files()
    end

    for args <- [[], ["--dry-run"]] do
      test "does not change the repository tree (#{inspect(args)})", %{dir: dir, script: script} do
        out = Path.join(dir, "out")
        result = Sim.script(dir, script, unquote(args) ++ good_args(out))
        assert result.code == 0, result.out
        assert result.status == "", "the script changed the repository:\n#{result.status}"
      end
    end

    test "runs lint, then pushes the package one time", %{dir: dir, script: script} do
      out = Path.join(dir, "out")
      result = Sim.script(dir, script, good_args(out))
      assert result.code == 0, result.out
      assert [push] = chart_pushes(result)
      assert push.data == "#{@chart}:1.2.3"
      assert index(result, "helm", &(&1.data =~ ~r/\Alint /)) < index(result, "chart-push")
      assert Sim.package(result.pushed_chart).values["image"]["digest"] == @image_digest
    end

    test "fails and does not push if helm lint fails", %{dir: dir, script: script} do
      broken = %{"templates/bad.yaml" => "a: {{ .Values.image.repository"}
      out = Path.join(dir, "out")
      good = Sim.script(Path.join(dir, "good"), script, good_args(Path.join(dir, "good-out")))
      assert good.code == 0, good.out

      result = Sim.script(Path.join(dir, "bad"), script, good_args(out), chart_files: broken)
      assert result.code != 0
      assert chart_pushes(result) == []
      assert Path.wildcard(Path.join(out, "*.tgz")) == []
    end

    test "fails if helm push fails", %{dir: dir, script: script} do
      out = Path.join(dir, "out")
      result = Sim.script(dir, script, good_args(out), push_code: 1)
      assert index(result, "chart-push")
      assert result.code != 0
    end

    @good_digest "sha256:" <> String.duplicate("a", 64)
    for {version, digest} <- [
          {"", @good_digest},
          {"v1.2.3", @good_digest},
          {"1.2", @good_digest},
          {"01.2.3", @good_digest},
          {"1.2.3-", @good_digest},
          {"1.2.3-01", @good_digest},
          {"1.2.3+build", @good_digest},
          {"latest", @good_digest},
          {"1.2.3\nx: y", @good_digest},
          {"x\n1.2.3", @good_digest},
          {"1.2.3", ""},
          {"1.2.3", String.duplicate("a", 64)},
          {"1.2.3", "sha256:" <> String.duplicate("a", 63)},
          {"1.2.3", "sha256:" <> String.duplicate("a", 65)},
          {"1.2.3", "sha256:" <> String.duplicate("A", 64)},
          {"1.2.3", "sha512:" <> String.duplicate("a", 64)},
          {"1.2.3", @good_digest <> "\nx: y"},
          {"1.2.3", "1.2.3"}
        ] do
      test "refuses the arguments #{inspect({version, digest})}", %{dir: dir, script: script} do
        out = Path.join(dir, "out")
        good = Sim.script(Path.join(dir, "good"), script, good_args(Path.join(dir, "good-out")))
        assert good.code == 0, good.out

        args = ["--out", out, unquote(version), unquote(digest)]
        result = Sim.script(Path.join(dir, "bad"), script, args)
        assert result.code != 0, "the script accepted bad arguments: #{result.out}"
        assert chart_pushes(result) == []
        assert Path.wildcard(Path.join(out, "*.tgz")) == []
      end
    end

    for args <- [[], ["1.2.3"], ["--dry-run"], ["--dry-run", "1.2.3"]] do
      test "refuses missing arguments: #{inspect(args)}", %{dir: dir, script: script} do
        result = Sim.script(dir, script, unquote(args))
        assert result.code != 0
        assert chart_pushes(result) == []
      end
    end

    test "refuses an unknown option, so that a wrong --dry-run does not push",
         %{dir: dir, script: script} do
      result = Sim.script(dir, script, ["--dryrun", "1.2.3", @image_digest])
      assert result.code != 0
      assert chart_pushes(result) == []
    end
  end
end
