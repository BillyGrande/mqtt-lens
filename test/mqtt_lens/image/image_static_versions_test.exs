defmodule MqttLens.Image.StaticVersionsTest do
  # Fixed versions of Hex and Rebar3 in the Dockerfile (ml-y05.35.4.9). No Docker, no network.
  # The numbers are the acceptance criteria of the task.
  #   1 Hex and Rebar3 come from an https URL with a version, with "--sha512 <128 hex>" in the
  #     Dockerfile, before the first "mix deps.get". Mix supports this for Hex too:
  #     "mix archive.install <url> --sha512 <sum>". "mix local.hex X.Y.Z" is not sufficient:
  #     its checksum comes from the same server as the file.
  #   2 A wrong checksum stops the build: the RUN line does not hide a failed command, and the
  #     commands of the Dockerfile refuse a file with other bytes.
  #   3 "mix local.hex" or "mix local.rebar" with no fixed version is a violation.
  #   4 The Debian packages have no fixed version, and one comment line gives the reason.
  # Criterion 5 (the image builds on both platforms) is for image.yml and image_docker_test.exs.
  # No test here depends on one exact version number.
  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)
  @install_tasks ["local.hex", "local.rebar", "archive.install", "escript.install"]
  @version ~r/^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$/
  @versioned_url ~r{^https://\S+(/[a-z0-9_]+-\d+\.\d+\.\d+[^/]*|/download/v?\d+\.\d+\.\d+/[^/]+)$}
  @sha512 ~r/^[0-9a-f]{128}$/

  defp dockerfile, do: @root |> Path.join("Dockerfile") |> File.read!()

  # Instructions with the "\" continuations joined. Comment lines do not count, also not
  # between two continued lines (the same as in Docker).
  defp instructions(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> Enum.join("\n")
    |> String.replace(~r/\\\n/, " ")
    |> String.split("\n")
  end

  # Each command of an instruction, as a list of words without quotes.
  defp commands(instruction) do
    instruction
    |> String.split(~r/&&|[;|&]|\s\+\s|,\s/)
    |> Enum.map(fn command ->
      command
      |> String.replace(~r/["'`]/, "")
      |> String.split()
      |> Enum.take_while(&(not String.starts_with?(&1, "#")))
    end)
  end

  # All commands that install a Mix archive, an escript or Rebar: {task, args, instruction}.
  defp installs(text) do
    for instruction <- instructions(text),
        words <- commands(instruction),
        index = Enum.find_index(words, &(&1 in @install_tasks)) do
      {task, args} = words |> Enum.drop(index) |> List.pop_at(0)
      {task, args, instruction}
    end
  end

  defp sha512(args) do
    case OptionParser.parse(args, switches: [sha512: :string, force: :boolean]) do
      {opts, _, _} -> opts[:sha512] || ""
    end
  end

  # The words that are not an option and not the value of --sha512.
  defp positional(args) do
    {_, words, _} =
      OptionParser.parse(args,
        switches: [sha512: :string, force: :boolean, if_missing: :boolean]
      )

    words
  end

  defp source({"local.rebar", args, _}) do
    case positional(args) do
      ["rebar3", source] -> source
      _ -> ""
    end
  end

  defp source({_, args, _}), do: args |> positional() |> List.first("")

  defp fixed_version?({"local.hex", args, _}) do
    args |> positional() |> List.first("") =~ @version
  end

  defp fixed_version?(install), do: checked?(install)

  # --if-missing skips the checksum when a file is there. With no --force, mix asks a question.
  defp checked?({"local.hex", _, _}), do: false

  defp checked?({_, args, _} = install) do
    source(install) =~ @versioned_url and sha512(args) =~ @sha512 and "--force" in args and
      "--if-missing" not in args
  end

  defp unpinned(text) do
    for {task, args, _} = install <- installs(text), not fixed_version?(install) do
      Enum.join(["mix", task | args], " ")
    end
  end

  defp hex_install?({"archive.install", _, _} = install), do: source(install) =~ ~r{/hex-\d}
  defp hex_install?({task, _, _}), do: task == "local.hex"

  defp rebar_install?({task, _, _}), do: task == "local.rebar"

  # A failed command must fail the RUN: only "&&" can join the commands.
  defp stops_the_build?(instruction) do
    instruction =~ ~r/^RUN\s/i and not (String.replace(instruction, "&&", "") =~ ~r/[;|&]/)
  end

  describe "criterion 3: the rule for a fixed version" do
    @sum String.duplicate("0a", 64)

    test "finds each install with no fixed version" do
      for line <- [
            "RUN mix local.hex --force",
            "RUN mix local.rebar --force",
            "RUN mix local.hex --force # 9.8.7",
            "RUN mix local.hex 9.8 --force",
            "RUN mix local.hex latest --force",
            "RUN mix local.hex --if-missing --force",
            "RUN apt-get update && mix local.hex --force",
            "RUN true \\\n  && mix \\\n  # a comment\n  local.rebar --force",
            ~s(RUN ["mix", "local.hex", "--force"]),
            ~s(RUN sh -c "mix local.hex --force"),
            "RUN mix local.rebar rebar3 https://example.org/rebar3 --force",
            "RUN mix local.rebar rebar3 https://example.org/rebar3-9.8.7 --force",
            "RUN mix local.rebar rebar3 https://example.org/rebar3 --sha512 #{@sum} --force",
            "RUN mix local.rebar rebar3 http://example.org/rebar3-9.8.7 --sha512 #{@sum} --force",
            "RUN mix local.rebar rebar3 https://example.org/rebar3-9.8.7 --sha512 0a0a --force",
            "RUN mix local.rebar rebar3 https://example.org/rebar3-9.8.7 --sha256 #{@sum} --force",
            "RUN mix local.rebar rebar3 https://example.org/rebar3-9.8.7 --sha512 #{@sum} --force --if-missing",
            "RUN mix archive.install https://example.org/hex-9.8.7.ez --force",
            "RUN mix archive.install hex phx_new --force"
          ] do
        assert length(unpinned(line)) == 1, "no violation found in: #{line}"
      end

      assert length(unpinned("RUN mix local.hex --force && mix local.rebar --force")) == 2
      assert length(unpinned("RUN mix do local.hex --force + local.rebar --force")) == 2
    end

    test "accepts a fixed version, and does not read comments" do
      for line <- [
            "# mix local.hex --force",
            "RUN mix deps.get --only prod",
            "RUN mix local.hex 9.8.7 --force",
            "RUN mix local.hex --force 9.8.7",
            "RUN mix archive.install https://example.org/1.2.0/hex-9.8.7-otp-1.ez --sha512 #{@sum} --force",
            "RUN mix local.rebar rebar3 https://example.org/1.2.0/rebar3-9.8.7-otp-1 --sha512 #{@sum} --force",
            "RUN mix local.rebar rebar3 \\\n  https://example.org/releases/download/9.8.7/rebar3 \\\n  --sha512=#{@sum} --force"
          ] do
        assert unpinned(line) == [], "false violation in: #{line}"
      end
    end

    test "the Dockerfile has no install with no fixed version" do
      assert unpinned(dockerfile()) == []
    end
  end

  describe "criterion 1: Hex and Rebar3 have a checksum in the Dockerfile" do
    test "Hex: versioned https URL and --sha512" do
      found = Enum.filter(installs(dockerfile()), &hex_install?/1)
      assert found != [], "the Dockerfile does not install Hex"

      for {task, args, _} = install <- found do
        assert checked?(install),
               "Hex has no checksum in the Dockerfile: #{Enum.join(["mix", task | args], " ")}"
      end
    end

    test "Rebar3: versioned https URL and --sha512" do
      found = Enum.filter(installs(dockerfile()), &rebar_install?/1)
      assert found != [], "the Dockerfile does not install Rebar3"

      for {task, args, _} = install <- found do
        assert checked?(install),
               "Rebar3 has no checksum in the Dockerfile: #{Enum.join(["mix", task | args], " ")}"
      end
    end

    test "the checked installs are before the first mix deps command" do
      before =
        dockerfile()
        |> instructions()
        |> Enum.flat_map(&commands/1)
        |> Enum.take_while(fn words ->
          not Enum.any?(words, &String.starts_with?(&1, "deps."))
        end)
        |> Enum.map_join("\n", &("RUN " <> Enum.join(&1, " ")))
        |> installs()
        |> Enum.filter(&checked?/1)

      assert Enum.any?(before, &hex_install?/1), "no checked Hex before mix deps.get"
      assert Enum.any?(before, &rebar_install?/1), "no checked Rebar3 before mix deps.get"
    end
  end

  describe "criterion 2: a wrong checksum stops the build" do
    @describetag :tmp_dir

    test "the rule finds a RUN that hides a failed command" do
      assert stops_the_build?("RUN mix a && mix b")

      for line <- [
            "RUN mix a || true",
            "RUN mix a; mix b",
            "RUN mix a | cat",
            "RUN mix a &",
            "mix a"
          ] do
        refute stops_the_build?(line), "not found: #{line}"
      end
    end

    test "no install in the Dockerfile hides a failed command" do
      found = installs(dockerfile())
      assert found != []

      for {_, _, instruction} <- found do
        assert stops_the_build?(instruction), "a failure does not stop the build: #{instruction}"
      end
    end

    # Runs the commands of the Dockerfile with a local file in place of the URL. MIX_HOME is an
    # empty folder, so the Hex and Rebar3 of this machine are not used and do not change.
    test "the commands of the Dockerfile refuse a file with other bytes", %{tmp_dir: tmp_dir} do
      found = Enum.filter(installs(dockerfile()), &checked?/1)
      assert Enum.any?(found, &hex_install?/1), "no Hex install with a checksum"
      assert Enum.any?(found, &rebar_install?/1), "no Rebar3 install with a checksum"

      for {{task, args, _} = install, index} <- Enum.with_index(found) do
        url = source(install)
        dir = Path.join(tmp_dir, "#{index}")
        home = Path.join(dir, "home")
        File.mkdir_p!(home)
        file = Path.join(dir, Path.basename(url))
        File.write!(file, "these are not the bytes of the release")
        args = Enum.map(args, &if(&1 == url, do: file, else: &1))

        {out, status} =
          System.cmd("mix", [task | args],
            cd: dir,
            env: [{"MIX_HOME", home}, {"MIX_ARCHIVES", nil}],
            stderr_to_stdout: true
          )

        assert status != 0, "mix #{task} accepted a file with other bytes"
        assert out =~ "SHA-512 checksum", "mix #{task} failed for a different reason: #{out}"

        assert home |> Path.join("**") |> Path.wildcard() |> Enum.filter(&File.regular?/1) == []
      end
    end
  end

  describe "criterion 4: Debian packages" do
    test "apt-get installs packages with no fixed version" do
      installs =
        for instruction <- instructions(dockerfile()),
            words <- commands(instruction),
            "apt-get" in words and "install" in words,
            do: words

      assert installs != []

      for words <- installs, word <- words do
        refute word =~ ~r/^[a-z0-9][a-z0-9.+-]*=/, "Debian package with a fixed version: #{word}"
      end
    end

    test "one comment line says why the Debian packages have no fixed version" do
      comments =
        dockerfile()
        |> String.split("\n")
        |> Enum.map(&String.trim/1)
        |> Enum.filter(&String.starts_with?(&1, "#"))

      assert Enum.any?(comments, fn line ->
               line =~ ~r/\bDebian packages\b/i and line =~ ~r/\bdigest\b/i and
                 line =~ ~r/\bsecurity updates?\b/i
             end),
             "no comment line with: Debian packages, digest, security updates"
    end
  end
end
