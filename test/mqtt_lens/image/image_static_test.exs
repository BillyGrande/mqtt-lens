defmodule MqttLens.Image.StaticTest do
  # Static contract of the container image files (ml-yb9.1). No Docker needed.
  #   1 Dockerfile: every FROM image is pinned by digest (@sha256:<64 hex>), builder and runtime.
  #   2 Dockerfile: the final stage sets USER 65532 (uid, optionally :65532) and
  #     ENTRYPOINT in exec form with the release script /app/bin/mqtt_lens.
  #   3 Dockerfile: the release is built with MIX_ENV=prod and mix release; the image sets
  #     RELEASE_DISTRIBUTION=none; no ADD from a URL.
  #   4 .dockerignore: excludes .git, _build, deps, node_modules and .beads.
  #   5 image.yml: runs on pull_request, builds linux/amd64 and linux/arm64 with buildx,
  #     writes a CycloneDX SBOM and uploads it with actions/upload-artifact, never pushes
  #     (no "push: true", no registry login), and has read-only contents permission.
  #   6 image-check.sh exists, is executable, and checks uid, entrypoint and *.so.
  #   7 integration.sh runs "mix test --only docker"; test_helper.exs excludes :docker.
  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)

  defp read!(rel), do: @root |> Path.join(rel) |> File.read!()

  defp dockerfile_lines do
    "Dockerfile"
    |> read!()
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  end

  defp from_lines, do: Enum.filter(dockerfile_lines(), &Regex.match?(~r/^FROM\s/i, &1))

  describe "Dockerfile" do
    test "has a builder stage and a runtime stage" do
      assert length(from_lines()) >= 2
    end

    test "every FROM image is pinned by digest" do
      for line <- from_lines() do
        assert line =~ ~r/^FROM\s+(--platform=\S+\s+)?\S+@sha256:[0-9a-f]{64}(\s+AS\s+\S+)?$/i,
               "FROM not pinned by digest: #{line}"
      end
    end

    test "no FROM uses a floating latest tag" do
      for line <- from_lines() do
        refute line =~ ~r/:latest\b/, "floating tag: #{line}"
      end
    end

    test "final stage runs as uid 65532" do
      lines = dockerfile_lines()
      users = Enum.filter(lines, &Regex.match?(~r/^USER\s/i, &1))
      assert users != []
      assert List.last(users) =~ ~r/^USER\s+65532(:65532)?$/i
      last_from = Enum.find_index(lines, &(&1 == List.last(from_lines())))
      last_user = Enum.find_index(lines, &(&1 == List.last(users)))
      assert last_user > last_from
    end

    test "entrypoint is the release script in exec form" do
      eps = Enum.filter(dockerfile_lines(), &Regex.match?(~r/^ENTRYPOINT\s/i, &1))
      assert eps != []
      assert List.last(eps) =~ ~r/^ENTRYPOINT\s+\["\/app\/bin\/mqtt_lens"/i
    end

    test "builds a prod release and turns Erlang distribution off" do
      text = read!("Dockerfile")
      assert text =~ ~r/MIX_ENV=prod/
      assert text =~ ~r/mix release/
      assert text =~ ~r/RELEASE_DISTRIBUTION=none/
    end

    test "does not fetch from a URL with ADD" do
      refute Enum.any?(dockerfile_lines(), &Regex.match?(~r/^ADD\s+https?:/i, &1))
    end
  end

  describe ".dockerignore" do
    test "excludes the build and secret paths" do
      entries =
        ".dockerignore"
        |> read!()
        |> String.split("\n")
        |> Enum.map(&(&1 |> String.trim() |> String.trim_trailing("/")))

      for path <- [".git", "_build", "deps", "node_modules", ".beads"] do
        assert path in entries, ".dockerignore lacks #{path}"
      end
    end
  end

  describe "image.yml" do
    setup do
      {:ok, text: read!(".github/workflows/image.yml")}
    end

    test "runs on pull_request", %{text: text} do
      assert text =~ ~r/^\s*pull_request:/m
    end

    test "builds both platforms with buildx", %{text: text} do
      assert text =~ "linux/amd64"
      assert text =~ "linux/arm64"
      assert text =~ ~r/buildx|docker\/setup-buildx-action|docker\/build-push-action/
    end

    test "writes a CycloneDX SBOM and uploads it", %{text: text} do
      assert text =~ ~r/cyclonedx/i
      assert text =~ "actions/upload-artifact"
    end

    test "never pushes to a registry", %{text: text} do
      refute text =~ ~r/push:\s*true/
      refute text =~ "docker/login-action"
      refute text =~ "--push"
    end

    test "has read-only contents permission", %{text: text} do
      assert text =~ ~r/permissions:\s*\n\s+contents:\s*read/
      refute text =~ ~r/contents:\s*write/
    end

    test "every action is pinned by commit sha", %{text: text} do
      uses = Regex.scan(~r/^\s*-?\s*uses:\s*(\S+)/m, text, capture: :all_but_first)
      assert uses != []

      for [ref] <- uses do
        assert ref =~ ~r/@[0-9a-f]{40}$/, "action not pinned by sha: #{ref}"
      end
    end
  end

  describe "scripts and test setup" do
    test "image-check.sh is executable and checks uid, entrypoint and *.so" do
      path = Path.join(@root, "scripts/ci/image-check.sh")
      assert File.exists?(path)
      assert Bitwise.band(File.stat!(path).mode, 0o111) != 0
      text = File.read!(path)
      assert text =~ ~r/set -euo pipefail/
      assert text =~ ~r/\.so/
      assert text =~ ~r/[Ee]ntrypoint/
      assert text =~ ~r/uid|User/
    end

    test "integration.sh runs the :docker tests" do
      assert read!("scripts/ci/integration.sh") =~ "mix test --only docker"
    end

    test "test_helper.exs excludes :docker by default" do
      assert read!("test/test_helper.exs") =~ ~r/exclude:\s*\[[^\]]*:docker/
    end
  end
end
