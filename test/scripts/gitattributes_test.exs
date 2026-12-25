defmodule MqttLens.GitattributesTest do
  # Tests for .gitattributes (ml-5qk, criterion 5).
  #
  # Some tests and scripts read the exact bytes of a file on disk. A checkout with
  # core.autocrlf=true (usual on Windows) writes CRLF line endings when .gitattributes does
  # not tell git to use LF. Then the bytes on disk are not the bytes in git.
  #
  # The files in @pinned, and what reads their bytes:
  #   - lib/mqtt_lens/config/files.ex: SHA-256 pin in test/mqtt_lens/config_files_test.exs.
  #   - config/tool-sums.txt: scripts/ci/tool-sums.sh compares whole fields. A CR at the
  #     end of a line is part of the last field.
  #   - patches/emqtt_frame.patch: scripts/ci/patch-deps.sh applies it with --fuzz=0.
  # Bash and the kernel read each script with a "#!" line. A CR there is an error.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @attributes Path.join(@root, ".gitattributes")

  @pinned [
    "lib/mqtt_lens/config/files.ex",
    "config/tool-sums.txt",
    "patches/emqtt_frame.patch"
  ]

  @favicon "priv/static/favicon.ico"

  # No git configuration of the user or of the machine, and no repository from a git hook.
  @git_env [
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_ATTR_NOSYSTEM", "1"},
    {"GIT_DIR", nil},
    {"GIT_WORK_TREE", nil},
    {"GIT_INDEX_FILE", nil},
    {"GIT_AUTHOR_NAME", "Test Author"},
    {"GIT_AUTHOR_EMAIL", "test@example.invalid"},
    {"GIT_COMMITTER_NAME", "Test Author"},
    {"GIT_COMMITTER_EMAIL", "test@example.invalid"}
  ]

  defp git(dir, args) do
    args = ["-c", "core.attributesFile=/dev/null" | args]
    {out, code} = System.cmd("git", args, cd: dir, env: @git_env, stderr_to_stdout: true)
    assert code == 0, "git #{Enum.join(args, " ")} failed (#{code}): #{out}"
    out
  end

  # The attributes `text` and `eol` of each path: %{path => %{"text" => _, "eol" => _}}.
  defp attributes(paths) do
    @root
    |> git(["check-attr", "-z", "text", "eol", "--" | paths])
    |> String.split(<<0>>, trim: true)
    |> Enum.chunk_every(3)
    |> Enum.reduce(%{}, fn [path, name, value], acc ->
      Map.update(acc, path, %{name => value}, &Map.put(&1, name, value))
    end)
  end

  defp scripts do
    @root
    |> git(["ls-files", "-z", "--", "*.sh", ".githooks"])
    |> String.split(<<0>>, trim: true)
  end

  defp read!(path), do: @root |> Path.join(path) |> File.read!()

  # A repository with the pinned files and a script. It has LF line endings in git.
  defp source_repo!(dir, attributes?) do
    repo = Path.join(dir, "source")
    File.mkdir!(repo)
    git(repo, ["init", "-q", "-b", "main"])

    for path <- copied() do
      target = Path.join(repo, path)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(@root, path), target)
    end

    if attributes?, do: File.cp!(@attributes, Path.join(repo, ".gitattributes"))
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-q", "-m", "files"])
    repo
  end

  defp copied, do: @pinned ++ ["scripts/ci/tool-sums.sh", @favicon]

  # A checkout as on a machine with core.autocrlf=true.
  defp autocrlf_clone!(dir, repo) do
    clone = Path.join(dir, "clone")
    git(dir, ["clone", "-q", "-c", "core.autocrlf=true", repo, clone])
    clone
  end

  describe "git check-attr" do
    test "each pinned file is text with LF line endings" do
      attributes = attributes(@pinned)

      for path <- @pinned do
        assert File.regular?(Path.join(@root, path)), "#{path} does not exist"
        assert %{"text" => text, "eol" => "lf"} = attributes[path], path
        assert text in ["set", "auto"], "#{path}: text is #{text}"
      end
    end

    test "each shell script and git hook is text with LF line endings" do
      scripts = scripts()
      assert "scripts/ci/tool-sums.sh" in scripts
      assert ".githooks/pre-commit" in scripts
      attributes = attributes(scripts)

      wrong =
        Enum.reject(scripts, fn path ->
          attributes[path]["eol"] == "lf" and attributes[path]["text"] in ["set", "auto"]
        end)

      assert wrong == []
    end

    test "git does not change the line endings of a binary file" do
      assert attributes([@favicon])[@favicon]["text"] == "unset"
    end
  end

  describe "the repository" do
    # CRLF in the index and an eol attribute: git status shows the file as changed.
    test "no text file has CRLF in the index" do
      crlf =
        @root
        |> git(["ls-files", "--eol"])
        |> String.split("\n", trim: true)
        |> Enum.filter(&String.starts_with?(&1, ["i/crlf", "i/mixed"]))

      assert crlf == []
    end
  end

  describe "a checkout with core.autocrlf=true" do
    setup do
      dir = MqttLens.TestTmpDir.make!("gitattributes")
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "has the same bytes as git, and git status is clean", %{dir: dir} do
      clone = autocrlf_clone!(dir, source_repo!(dir, true))

      for path <- copied() do
        assert File.read!(Path.join(clone, path)) == read!(path), "#{path} has other bytes"
      end

      assert git(clone, ["status", "--porcelain"]) == ""
    end

    # Control: without .gitattributes the same checkout has CRLF.
    test "without .gitattributes, each pinned file gets CRLF", %{dir: dir} do
      clone = autocrlf_clone!(dir, source_repo!(dir, false))

      for path <- @pinned do
        assert File.read!(Path.join(clone, path)) == String.replace(read!(path), "\n", "\r\n"),
               "#{path} did not get CRLF, so this test cannot find the fault"
      end
    end
  end
end
