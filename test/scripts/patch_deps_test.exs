defmodule MqttLens.PatchDepsScriptTest do
  # Contract of the build-time patch of emqtt (ml-y05.35.3.1).
  #
  # patches/emqtt_frame.patch: a unified diff for the Hex source of emqtt. The paths in it are
  # a/src/emqtt_frame.erl and b/src/emqtt_frame.erl (so: patch -p1 in deps/emqtt).
  #
  # scripts/ci/patch-deps.sh [ROOT]   (default: the repository root of the script)
  #   - It applies ROOT/patches/emqtt_frame.patch to ROOT/deps/emqtt.
  #   - Exit 0: the source has the patch, and no ROOT/_build/<env>/lib/emqtt has the module of
  #     the source before the patch. The next mix command compiles emqtt again.
  #   - It looks at the module, not at the file times: a cache or a copy can change the times.
  #   - A second run changes no file.
  #   - Each problem (the patch does not apply, no patch file, no source): exit not 0, a
  #     message with the name of the patch file, and no change of the source.
  #   - ROOT can be a folder in a git work tree that git ignores.
  #
  # `mix deps.get` in this project runs the script and stops when the script stops. Each build
  # path (make setup, CI, the Dockerfile, make e2e) starts with `mix deps.get`.
  #
  # scripts/ci/image-check.sh <image>: when the image has /app/lib (a release), it must have
  # the patched emqtt_frame module. (Tag :docker, run with "mix test --only docker".)
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "scripts/ci/patch-deps.sh")
  @image_check Path.join(@root, "scripts/ci/image-check.sh")
  @patch_file "patches/emqtt_frame.patch"
  @patch Path.join(@root, @patch_file)
  @source "deps/emqtt/src/emqtt_frame.erl"
  @beam "lib/emqtt/ebin/emqtt_frame.beam"
  @append "lists:append(UserProps, [Pair])"

  # A Hex registry on this computer, made only from mix.lock. `mix deps.get` always reads the
  # registry, also when the lock and deps/ are complete.
  #
  # The tests do not copy cache.bin from the Hex home, because Hex does not always write it
  # (ml-56g). The solver of Hex also fetches the optional packages that are not in the lock, and
  # does not wait for them. When one of these answers is late, `Registry.persist` returns
  # before the write, and mix can stop before the file exists. So the Hex home here is empty.
  #
  # The format is the public one of the registry (hexpm/specifications, registry-v2): gzip of
  # the protobuf message Signed, with the message Package in it.
  defmodule Registry do
    @behaviour Plug

    # The packages of the lock have one version, the locked one. A package that is only an
    # optional dependency has no version.
    def packages(lock) do
      locked = for {_app, entry} <- lock, elem(entry, 0) == :hex, do: entry

      optional =
        for entry <- locked, {_app, _requirement, opts} <- elem(entry, 5), into: %{} do
          name = to_string(opts[:hex])
          {name, package(name, [])}
        end

      for {:hex, name, version, inner, _managers, deps, "hexpm", outer} <- locked,
          into: optional do
        name = to_string(name)
        {name, package(name, [release(version, inner, deps, outer)])}
      end
    end

    defp package(name, releases) do
      payload = [Enum.map(releases, &field(1, &1)), field(2, name), field(3, "hexpm")]
      :zlib.gzip(field(1, payload))
    end

    defp release(version, inner, deps, outer) do
      [
        field(1, version),
        field(2, Base.decode16!(inner, case: :lower)),
        for({app, requirement, opts} <- deps, do: field(3, dependency(app, requirement, opts))),
        field(5, Base.decode16!(outer, case: :lower))
      ]
    end

    defp dependency(app, requirement, opts) do
      optional = if opts[:optional], do: 1, else: 0

      [
        field(1, to_string(opts[:hex])),
        field(2, requirement),
        <<3::5, 0::3, optional>>,
        field(4, to_string(app))
      ]
    end

    # A protobuf field with a length: string, bytes or message.
    defp field(number, data), do: [<<number::5, 2::3>>, varint(IO.iodata_length(data)), data]

    defp varint(n) when n < 128, do: <<n>>
    defp varint(n), do: <<1::1, rem(n, 128)::7, varint(div(n, 128))::binary>>

    @impl true
    def init(packages), do: packages

    @impl true
    def call(%{path_info: ["packages", name]} = conn, packages)
        when is_map_key(packages, name),
        do: Plug.Conn.send_resp(conn, 200, packages[name])

    def call(conn, _packages), do: Plug.Conn.send_resp(conn, 404, "")
  end

  # --- Sources and modules before and after the patch ---

  defp patch(dir, args) do
    System.cmd("patch", ["-p1", "--force", "-d", dir, "-i", @patch] ++ args,
      stderr_to_stdout: true
    )
  end

  # Copy deps/emqtt of this repository to `dir`, with the source as Hex gives it. The source
  # of this repository can have the patch or not.
  defp copy_original_emqtt!(dir) do
    copy_emqtt!(dir)

    with true <- File.exists?(@patch),
         {_, 0} <- patch(dir, ["--reverse", "--dry-run"]) do
      {_, 0} = patch(dir, ["--reverse", "--no-backup-if-mismatch"])
    end

    text = File.read!(Path.join(dir, "src/emqtt_frame.erl"))

    assert text =~ @append,
           "cannot make the source before the patch from deps/emqtt. " <>
             "Fetch it again: mix deps.clean emqtt && mix deps.get"

    text
  end

  defp copy_emqtt!(dir) do
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(Path.join(@root, "deps/emqtt"), dir)
    File.rm_rf!(Path.join(dir, "_build"))
  end

  defp patched_source!(tmp_dir) do
    assert File.exists?(@patch), "#{@patch_file} is missing"
    dir = Path.join(tmp_dir, "expected/emqtt")
    copy_original_emqtt!(dir)
    {out, status} = patch(dir, ["--no-backup-if-mismatch"])
    assert status == 0, "#{@patch_file} does not apply to emqtt:\n#{out}"
    File.read!(Path.join(dir, "src/emqtt_frame.erl"))
  end

  defp compile!(text, tmp_dir) do
    dir = Path.join(tmp_dir, "compile-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = Path.join(dir, "emqtt_frame.erl")
    File.write!(file, text)
    emqtt = Path.join(@root, "deps/emqtt")

    opts =
      for include <- [emqtt, Path.join(emqtt, "include"), Path.join(emqtt, "src")],
          do: {:i, String.to_charlist(include)}

    {:ok, :emqtt_frame, beam} =
      :compile.file(String.to_charlist(file), [:binary, :debug_info | opts])

    beam
  end

  defp md5(beam) when is_binary(beam) do
    {:ok, {:emqtt_frame, md5}} = :beam_lib.md5(beam)
    md5
  end

  defp read_lock do
    text = File.read!(Path.join(@root, "mix.lock"))
    {lock, _} = text |> Code.string_to_quoted!(emit_warnings: false) |> Code.eval_quoted()
    lock
  end

  # --- Fixture root for the script ---

  # A small root: the patch, mix.lock and deps/emqtt with the source before the patch.
  defp fixture!(tmp_dir) do
    root = Path.join(tmp_dir, "root")
    original = copy_original_emqtt!(Path.join(root, "deps/emqtt"))
    File.cp!(Path.join(@root, "mix.lock"), Path.join(root, "mix.lock"))
    File.mkdir_p!(Path.join(root, "patches"))
    if File.exists?(@patch), do: File.cp!(@patch, Path.join(root, @patch_file))
    {root, original}
  end

  defp put_beam!(root, env, beam) do
    path = Path.join([root, "_build", env, @beam])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, beam)
    File.write!(Path.join(Path.dirname(path), "emqtt.app"), "{application,emqtt,[]}.\n")
    path
  end

  defp run(root) do
    assert File.exists?(@script), "scripts/ci/patch-deps.sh is missing"
    System.cmd(@script, [root], stderr_to_stdout: true, cd: "/")
  end

  # All files below `dir`: path, time and content.
  defp snapshot(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        stat = File.lstat!(path, time: :posix),
        stat.type == :regular,
        into: %{},
        do: {Path.relative_to(path, dir), {stat.mtime, File.read!(path)}}
  end

  defp file_names(dir), do: dir |> snapshot() |> Map.keys() |> Enum.sort()

  defp source(root), do: File.read!(Path.join(root, @source))

  # The script must stop: exit not 0, the name of the patch file, no change in deps/.
  defp assert_stops(root) do
    before = snapshot(Path.join(root, "deps"))
    {out, status} = run(root)
    assert status != 0, "the script did not stop:\n#{out}"
    assert out =~ "emqtt_frame.patch"
    assert snapshot(Path.join(root, "deps")) == before, "the script changed deps/"
  end

  # Remove the folder also after a failure: the copies are big. ExUnit does not do this.
  defp clean_tmp_dir(%{tmp_dir: tmp_dir}) do
    on_exit(fn -> File.rm_rf!(tmp_dir) end)
    :ok
  end

  defp clean_tmp_dir(_), do: :ok

  setup :clean_tmp_dir

  describe "patch-deps.sh applies the patch" do
    @describetag :tmp_dir

    test "the script is executable" do
      assert File.exists?(@script), "scripts/ci/patch-deps.sh is missing"
      assert Bitwise.band(File.stat!(@script).mode, 0o111) == 0o111
    end

    test "the source has the patch and no other file is new", %{tmp_dir: tmp_dir} do
      {root, original} = fixture!(tmp_dir)
      names = file_names(root)

      assert {_, 0} = run(root)

      # Messages, so a failure does not print the full source.
      assert source(root) != original, "the source did not change"
      assert source(root) == patched_source!(tmp_dir), "the source is not the patched source"
      # No .orig and no .rej file.
      assert file_names(root) == names
    end

    test "a second run changes nothing, also after the compile", %{tmp_dir: tmp_dir} do
      {root, _} = fixture!(tmp_dir)
      assert {_, 0} = run(root)
      for env <- ["test", "prod"], do: put_beam!(root, env, compile!(source(root), tmp_dir))
      before = snapshot(root)

      assert {_, 0} = run(root)
      assert snapshot(root) == before, "the second run changed a file"
    end

    test "the source of this repository has the patch", %{tmp_dir: tmp_dir} do
      assert source(@root) == patched_source!(tmp_dir),
             "#{@source} does not have the patch. Run make setup."
    end
  end

  describe "patch-deps.sh and a _build folder from before the patch" do
    @describetag :tmp_dir

    test "removes the old module in each env and nothing else", %{tmp_dir: tmp_dir} do
      {root, original} = fixture!(tmp_dir)
      old = compile!(original, tmp_dir)
      paths = for env <- ["dev", "test", "prod"], do: put_beam!(root, env, old)
      other = Path.join(root, "_build/test/lib/gun/ebin/gun.beam")
      File.mkdir_p!(Path.dirname(other))
      File.write!(other, "gun")

      assert {_, 0} = run(root)

      for path <- paths, do: refute(File.exists?(path), "#{path} is still the old module")
      assert File.read!(other) == "gun"
    end

    test "removes the old module when the source has the patch and the module is newer",
         %{tmp_dir: tmp_dir} do
      {root, original} = fixture!(tmp_dir)
      assert {_, 0} = run(root)
      path = put_beam!(root, "test", compile!(original, tmp_dir))
      File.touch!(path, System.os_time(:second) + 3_600)

      assert {_, 0} = run(root)
      refute File.exists?(path)
    end
  end

  describe "patch-deps.sh stops" do
    @describetag :tmp_dir

    test "when a part of the patch does not apply", %{tmp_dir: tmp_dir} do
      {root, original} = fixture!(tmp_dir)
      # As in a different emqtt version.
      changed = String.replace(original, @append, "UserProps ++ [Pair]")
      assert changed != original
      File.write!(Path.join(root, @source), changed)
      assert_stops(root)
    end

    test "when the source is a different file", %{tmp_dir: tmp_dir} do
      {root, _} = fixture!(tmp_dir)
      File.write!(Path.join(root, @source), "-module(emqtt_frame).\n")
      assert_stops(root)
    end

    test "when the source is missing", %{tmp_dir: tmp_dir} do
      {root, _} = fixture!(tmp_dir)
      File.rm!(Path.join(root, @source))
      assert_stops(root)
    end

    test "when deps/emqtt is missing", %{tmp_dir: tmp_dir} do
      {root, _} = fixture!(tmp_dir)
      File.rm_rf!(Path.join(root, "deps/emqtt"))
      assert_stops(root)
    end

    test "when the patch file is missing", %{tmp_dir: tmp_dir} do
      {root, _} = fixture!(tmp_dir)
      File.rm_rf!(Path.join(root, @patch_file))
      assert_stops(root)
    end

    test "when the patch file is empty", %{tmp_dir: tmp_dir} do
      {root, _} = fixture!(tmp_dir)
      File.write!(Path.join(root, @patch_file), "")
      assert_stops(root)
    end
  end

  describe "mix deps.get in this project" do
    @describetag :tmp_dir
    @describetag timeout: 180_000

    # A copy of the project files, as in a new clone. The other dependencies are links.
    defp clone!(tmp_dir) do
      clone = Path.join(tmp_dir, "clone")
      File.mkdir_p!(Path.join(clone, "deps"))

      for name <- ["mix.exs", "mix.lock", ".tool-versions", "config", "scripts", "patches"],
          path = Path.join(@root, name),
          File.exists?(path),
          do: File.cp_r!(path, Path.join(clone, name))

      for name <- File.ls!(Path.join(@root, "deps")), name != "emqtt" do
        File.ln_s!(Path.join([@root, "deps", name]), Path.join([clone, "deps", name]))
      end

      original = copy_original_emqtt!(Path.join(clone, "deps/emqtt"))
      {clone, original}
    end

    setup do
      server =
        start_supervised!(
          {Bandit,
           plug: {Registry, Registry.packages(read_lock())},
           ip: :loopback,
           port: 0,
           startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      %{registry: "http://127.0.0.1:#{port}"}
    end

    # Hex uses only the registry of the test and an empty Hex home: no network, and no file of
    # the Hex home of the user. The registry has no signature, thus HEX_UNSAFE_REGISTRY. Hex
    # still compares the checksums with mix.lock.
    defp mix(clone, registry, args) do
      env = [
        {"MIX_ENV", "test"},
        {"HEX_HOME", Path.join(clone, ".hex-home")},
        {"HEX_MIRROR", registry},
        {"HEX_UNSAFE_REGISTRY", "1"},
        {"HEX_OFFLINE", nil},
        {"HEX_MIRROR_URL", nil},
        {"HEX_TRUSTED_MIRROR", nil},
        {"HEX_TRUSTED_MIRROR_URL", nil},
        {"HTTP_PROXY", nil},
        {"http_proxy", nil},
        {"MIX_BUILD_PATH", nil},
        {"MIX_BUILD_ROOT", nil},
        {"MIX_DEPS_PATH", nil},
        {"MIX_EXS", nil}
      ]

      System.cmd("mix", args, cd: clone, env: env, stderr_to_stdout: true)
    end

    defp built_md5(clone),
      do: [clone, "_build/test", @beam] |> Path.join() |> File.read!() |> md5()

    test "applies the patch, and mix compiles an old _build again",
         %{tmp_dir: tmp_dir, registry: registry} do
      {clone, original} = clone!(tmp_dir)

      # The state of a cache from before the patch: the old source and the old module.
      File.mkdir_p!(Path.join(clone, "_build/test"))

      {_, 0} =
        System.cmd("cp", [
          "-a",
          Path.join(Mix.Project.build_path(), "lib"),
          Path.join(clone, "_build/test/lib")
        ])

      File.rm_rf!(Path.join(clone, "_build/test/lib/emqtt"))
      assert {_, 0} = mix(clone, registry, ["deps.compile", "emqtt"])
      old = built_md5(clone)
      lock = File.read!(Path.join(clone, "mix.lock"))

      {out, status} = mix(clone, registry, ["deps.get"])
      assert status == 0, out
      assert source(clone) != original, "mix deps.get did not apply #{@patch_file}"
      assert source(clone) == patched_source!(tmp_dir), "the source is not the patched source"
      assert File.read!(Path.join(clone, "mix.lock")) == lock

      # deps.loadpaths is the part of `mix compile` that compiles old dependencies.
      {out, status} = mix(clone, registry, ["deps.loadpaths"])
      assert status == 0, out
      assert built_md5(clone) != old, "_build has the module from before the patch"

      # A second run changes nothing.
      dirs = [Path.join(clone, "deps/emqtt"), Path.join(clone, "_build/test/lib/emqtt")]
      before = Enum.map(dirs, &snapshot/1)
      assert {_, 0} = mix(clone, registry, ["deps.get"])
      assert Enum.map(dirs, &snapshot/1) == before, "the second mix deps.get changed a file"
    end

    test "stops when the patch does not apply", %{tmp_dir: tmp_dir, registry: registry} do
      {clone, original} = clone!(tmp_dir)
      changed = String.replace(original, @append, "UserProps ++ [Pair]")
      File.write!(Path.join(clone, @source), changed)

      {out, status} = mix(clone, registry, ["deps.get"])
      assert status != 0, "mix deps.get did not stop:\n#{out}"
      assert out =~ "emqtt_frame.patch"
      assert source(clone) == changed, "the source changed, but the patch does not apply"
    end
  end

  describe "build paths" do
    defp lines(file) do
      @root
      |> Path.join(file)
      |> File.read!()
      |> String.replace("\\\n", " ")
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    end

    # The mix commands of a file, in sequence. `mix local.*` does not touch the dependencies.
    # `mix archive.install` does not touch them either, but it runs code from its source. So it
    # is left out only as "archive.install https://<host>/<path> --sha512 <128 hex>", with or
    # without --force (ml-y05.35.4.9). Each other form stays in the list. An ARG or ENV name
    # is not a value here: the Dockerfile has the values in the command.
    # The lookahead reads the arguments up to the end of the shell command and does not take
    # them, so a mix command in the arguments is also in the list.
    defp mix_commands(lines) do
      for line <- lines,
          [task, args] <-
            Regex.scan(~r/\bmix ([a-z][a-z._]*)(?=([^&|;]*))/, line, capture: :all_but_first),
          not String.starts_with?(task, "local."),
          not (task == "archive.install" and checked_archive?(args)),
          do: task
    end

    defp checked_archive?(args) do
      case args |> String.split() |> List.delete("--force") do
        [url, "--sha512", sum] ->
          url =~ ~r{\Ahttps://[A-Za-z0-9.-]+/[A-Za-z0-9._/-]+\z} and sum =~ ~r/\A[0-9a-f]{128}\z/

        _ ->
          false
      end
    end

    test "mix_commands leaves out an archive install only with an https URL and a SHA-512" do
      url = "https://example.org/installs/tool-1.2.3.ez"
      sum = String.duplicate("0a", 64)

      for args <- [
            "#{url} --sha512 #{sum} --force",
            "#{url} --sha512 #{sum}",
            "#{url}   --sha512 #{sum} --force ",
            "--force #{url} --sha512 #{sum}"
          ] do
        line = "RUN mix archive.install #{args}&& mix local.rebar --force && mix deps.get"
        assert mix_commands([line]) == ["deps.get"], args
      end

      for args <- [
            "",
            "--force",
            # No checksum, or not a SHA-512 in this command.
            "#{url} --force",
            "#{url} --sha512 --force",
            "#{url} --sha512 #{String.slice(sum, 1..-1//1)} --force",
            "#{url} --sha512 #{sum}0 --force",
            "#{url} --sha512 #{String.duplicate("0g", 64)} --force",
            "#{url} --sha256 #{sum} --force",
            "#{url} --force && echo --sha512 #{sum}",
            "#{url} --force ; echo --sha512 #{sum}",
            "#{url} --force # --sha512 #{sum}",
            "#{url} --sha512 #{sum} --sha512 #{String.duplicate("0b", 64)}",
            # An ARG or ENV name.
            "#{url} --sha512 $HEX_SHA512 --force",
            "#{url} --sha512 ${HEX_SHA512} --force",
            "$HEX_URL --sha512 #{sum} --force",
            "https://$HOST/tool-1.2.3.ez --sha512 #{sum} --force",
            # Not an https URL.
            "http://example.org/tool-1.2.3.ez --sha512 #{sum} --force",
            "tool-1.2.3.ez --sha512 #{sum} --force",
            "./tool-1.2.3.ez --sha512 #{sum} --force",
            "/tmp/tool-1.2.3.ez --sha512 #{sum} --force",
            "file:///tmp/tool-1.2.3.ez --sha512 #{sum} --force",
            "--sha512 #{sum} --force",
            # Not a file with a checksum: mix builds the archive from the source.
            "git #{url} --sha512 #{sum} --force",
            "git https://example.org/tool.git --force",
            "github example/tool --sha512 #{sum} --force",
            "github example/tool --force",
            "hex tool 1.2.3 --sha512 #{sum} --force",
            "hex tool 1.2.3 --force",
            # A different option or a second source.
            "#{url} --sha512 #{sum} --force --app tool",
            "#{url} #{url} --sha512 #{sum} --force"
          ] do
        line = "RUN mix archive.install #{args} && mix deps.get"
        assert mix_commands([line]) == ["archive.install", "deps.get"], args
      end

      # A good install does not hide the other commands of the line.
      good = "mix archive.install #{url} --sha512 #{sum} --force"
      assert mix_commands(["RUN #{good} && mix compile"]) == ["compile"]
      assert mix_commands(["RUN mix compile; #{good}"]) == ["compile"]
      assert mix_commands(["RUN mix archive.install $(mix run)"]) == ["archive.install", "run"]

      assert mix_commands(["RUN mix archive.build && mix archive"]) == [
               "archive.build",
               "archive"
             ]

      assert mix_commands(["RUN mix escript.install #{url}"]) == ["escript.install"]
    end

    test "each build path runs mix deps.get before each other mix command" do
      setup =
        "Makefile"
        |> lines()
        |> Enum.drop_while(&(not String.starts_with?(&1, "setup:")))

      assert hd(mix_commands(setup)) == "deps.get"

      for file <- [
            "Dockerfile",
            ".github/workflows/integration.yml",
            ".github/workflows/weekly-scan.yml",
            "scripts/ci/e2e.sh",
            "scripts/ci/no-native-libs.sh"
          ] do
        assert hd(mix_commands(lines(file))) == "deps.get", file
      end
    end

    test "the Dockerfile copies the patch and the script before mix deps.get" do
      before_get = Enum.take_while(lines("Dockerfile"), &(not String.contains?(&1, "deps.get")))
      copies = Enum.filter(before_get, &String.starts_with?(&1, "COPY "))

      assert Enum.any?(copies, &(&1 =~ ~r{\bpatches\b})), "no COPY of patches/"

      assert Enum.any?(copies, &(&1 =~ ~r{\bscripts/ci/patch-deps\.sh\b|\sscripts(/ci)?/?\s})),
             "no COPY of scripts/ci/patch-deps.sh"
    end

    test ".dockerignore does not exclude the patch and the script" do
      for entry <- lines(".dockerignore") do
        refute entry =~ ~r{^/?(\*\*/)?(patches|scripts)\b|\*\.(patch|sh)$}, entry
      end
    end
  end

  describe "emqtt stays a Hex dependency, so the audits check it" do
    test "mix.exs has only a version requirement for emqtt" do
      dep = Enum.find(Mix.Project.config()[:deps], &(elem(&1, 0) == :emqtt))
      assert {:emqtt, requirement} = dep
      assert {:ok, _} = Version.parse_requirement(requirement)
    end

    test "mix.lock has a Hex entry with checksums for the loaded version" do
      entry = read_lock()[:emqtt]
      assert elem(entry, 0) == :hex
      assert elem(entry, 1) == :emqtt
      assert elem(entry, 2) == to_string(Application.spec(:emqtt, :vsn))
      assert elem(entry, 3) =~ ~r/^[0-9a-f]{64}$/
      assert elem(entry, 6) == "hexpm"
      assert elem(entry, 7) =~ ~r/^[0-9a-f]{64}$/
    end
  end

  describe "image-check.sh and the emqtt module of the release" do
    @describetag :docker
    @describetag :tmp_dir
    @describetag timeout: 900_000

    defp docker(args), do: System.cmd("docker", args, stderr_to_stdout: true)

    # A small image that is correct for all other checks, with `files` below /app/lib.
    defp build_image!(tmp_dir, files) do
      dir = Path.join(tmp_dir, "image")

      for {path, content} <- files do
        file = Path.join([dir, "lib", path])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, content)
      end

      File.write!(Path.join(dir, "Dockerfile"), """
      FROM alpine:3.20
      RUN mkdir -p /app/bin && printf '#!/bin/sh\\nexit 0\\n' > /app/bin/mqtt_lens && chmod 755 /app/bin/mqtt_lens
      COPY lib /app/lib
      USER 65532:65532
      ENTRYPOINT ["/app/bin/mqtt_lens"]
      """)

      tag = "mlimg-emqtt:#{System.unique_integer([:positive])}"
      {out, status} = docker(["build", "-q", "-t", tag, dir])
      assert status == 0, out
      on_exit(fn -> docker(["rmi", "-f", tag]) end)
      tag
    end

    # As mix release writes a module.
    defp stripped(beam) do
      {:ok, beam} = Mix.Release.strip_beam(beam)
      beam
    end

    defp image_check(tag), do: System.cmd(@image_check, [tag], stderr_to_stdout: true)

    @image_beam "emqtt-1.16.2/ebin/emqtt_frame.beam"

    test "accepts a release with the patched module", %{tmp_dir: tmp_dir} do
      beam = tmp_dir |> patched_source!() |> compile!(tmp_dir) |> stripped()
      {out, status} = tmp_dir |> build_image!([{@image_beam, beam}]) |> image_check()
      assert status == 0, out
    end

    test "fails for a release with the module from before the patch", %{tmp_dir: tmp_dir} do
      original = copy_original_emqtt!(Path.join(tmp_dir, "original/emqtt"))
      beam = original |> compile!(tmp_dir) |> stripped()
      {out, status} = tmp_dir |> build_image!([{@image_beam, beam}]) |> image_check()
      assert status != 0, "image-check.sh accepts the module from before the patch"
      assert out =~ "emqtt"
    end

    test "fails for a release with no emqtt_frame module", %{tmp_dir: tmp_dir} do
      files = [{"emqtt-1.16.2/ebin/emqtt.app", "{application,emqtt,[]}.\n"}]
      {out, status} = tmp_dir |> build_image!(files) |> image_check()
      assert status != 0, "image-check.sh accepts a release with no emqtt_frame module"
      assert out =~ "emqtt"
    end

    test "the module of the real image parses user properties in linear time" do
      tag = "mqtt-lens-test:#{System.unique_integer([:positive])}"
      {out, status} = docker(["build", "-t", tag, @root])
      assert status == 0, "docker build failed:\n#{out}"
      on_exit(fn -> docker(["rmi", "-f", tag]) end)

      # A PUBLISH with 50 000 empty user properties: 250 000 bytes of properties (varint
      # 144, 161, 15). The best of 3 runs. The limit is the one of emqtt_parse_test.exs.
      code = """
      props = :binary.copy(<<0x26, 0::32>>, 50_000)
      body = <<3::16, "a/b", 144, 161, 15, props::binary>>
      size = byte_size(body)
      len = <<1::1, rem(size, 128)::7, 1::1, rem(div(size, 128), 128)::7, div(size, 16_384)>>
      packet = <<0x30, len::binary, body::binary>>
      state = :emqtt_frame.initial_parse_state(%{version: 5, max_size: 264_192})

      times =
        for _ <- 1..3 do
          {us, {:ok, _, "", _}} = :timer.tc(fn -> :emqtt_frame.parse(packet, state) end)
          us
        end

      IO.puts("best_us=" <> Integer.to_string(Enum.min(times)))
      """

      fixtures = Path.join(@root, "test/support/image")

      {out, status} =
        docker([
          "run",
          "--rm",
          "-v",
          "#{fixtures}/mqtt-lens.toml:/etc/mqtt-lens/mqtt-lens.toml:ro",
          "-v",
          "#{fixtures}/secrets:/run/secrets/mqtt-lens:ro",
          tag,
          "eval",
          code
        ])

      assert status == 0, out
      assert [_, us] = Regex.run(~r/best_us=(\d+)/, out)
      assert String.to_integer(us) < 1_000_000, "best of 3 runs: #{us} microseconds"
    end
  end
end
