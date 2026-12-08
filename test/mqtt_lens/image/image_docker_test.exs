defmodule MqttLens.Image.DockerTest do
  # Docker contract of the container image (ml-yb9.1). Tag :docker: run with
  # "mix test --only docker" (make integration). test_helper.exs excludes the tag.
  #
  # scripts/ci/image-check.sh <image> contract:
  #   exit 0 when the image user is not root (uid != 0), the entrypoint is
  #   ["/app/bin/mqtt_lens" ...], and no *.so file is under /app. Otherwise exit non-zero
  #   and print the reason on stderr. Fixture images are small alpine images; the script
  #   must not need the real release. (No-native-libs of the build is covered by
  #   scripts/ci/no-native-libs.sh.)
  #
  # Real image: build from Dockerfile, run with --read-only and a tmpfs /tmp, and
  # GET http://127.0.0.1:<mapped port>/healthz on the ops port 9090 gives 200 "ok".
  use ExUnit.Case, async: false

  @moduletag :docker
  @moduletag timeout: 900_000

  @root Path.expand("../../..", __DIR__)
  @check Path.join(@root, "scripts/ci/image-check.sh")
  @fixtures Path.join(@root, "test/support/image")
  @base "alpine:3.20"

  defp docker(args), do: System.cmd("docker", args, stderr_to_stdout: true)

  defp build_fixture(tag, dockerfile) do
    dir = Path.join(System.tmp_dir!(), "img-fixture-#{tag}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "Dockerfile"), dockerfile)
    {_, 0} = docker(["build", "-q", "-t", tag, dir])
    on_exit(fn -> docker(["rmi", "-f", tag]) end)
    File.rm_rf!(dir)
  end

  defp fixture(extra_run, user, entrypoint) do
    """
    FROM #{@base}
    RUN mkdir -p /app/bin && printf '#!/bin/sh\\nexit 0\\n' > /app/bin/mqtt_lens && chmod 755 /app/bin/mqtt_lens #{extra_run}
    USER #{user}
    ENTRYPOINT #{entrypoint}
    """
  end

  defp check(tag), do: System.cmd(@check, [tag], stderr_to_stdout: true)

  describe "image-check.sh" do
    test "accepts a good image" do
      build_fixture("mlimg-good", fixture("", "65532:65532", ~s(["/app/bin/mqtt_lens"])))
      assert {_, 0} = check("mlimg-good")
    end

    test "fails when the image runs as root" do
      build_fixture("mlimg-root", fixture("", "0", ~s(["/app/bin/mqtt_lens"])))
      assert {out, rc} = check("mlimg-root")
      assert rc != 0
      assert out =~ ~r/root|uid/i
    end

    test "fails when no user is set (default root)" do
      build_fixture("mlimg-nouser", """
      FROM #{@base}
      RUN mkdir -p /app/bin && printf '#!/bin/sh\\n' > /app/bin/mqtt_lens && chmod 755 /app/bin/mqtt_lens
      ENTRYPOINT ["/app/bin/mqtt_lens"]
      """)

      assert {_, rc} = check("mlimg-nouser")
      assert rc != 0
    end

    test "fails when the entrypoint is not the release" do
      build_fixture("mlimg-ep", fixture("", "65532:65532", ~s(["/bin/sh"])))
      assert {out, rc} = check("mlimg-ep")
      assert rc != 0
      assert out =~ ~r/entrypoint/i
    end

    test "fails when a .so file is in the release" do
      build_fixture(
        "mlimg-so",
        fixture("&& touch /app/bin/nif.so", "65532:65532", ~s(["/app/bin/mqtt_lens"]))
      )

      assert {out, rc} = check("mlimg-so")
      assert rc != 0
      assert out =~ ~r/\.so/
    end

    test "fails for an image that does not exist" do
      assert {_, rc} = check("mlimg-does-not-exist-xyz")
      assert rc != 0
    end
  end

  describe "real image" do
    test "builds, passes image-check.sh, and answers /healthz read-only" do
      tag = "mqtt-lens-test:#{System.unique_integer([:positive])}"
      {out, rc} = docker(["build", "-t", tag, @root])
      assert rc == 0, "docker build failed:\n#{out}"
      on_exit(fn -> docker(["rmi", "-f", tag]) end)

      assert {_, 0} = check(tag)

      name = "mlimg-run-#{System.unique_integer([:positive])}"

      {_, 0} =
        docker([
          "run",
          "-d",
          "--name",
          name,
          "--read-only",
          "--tmpfs",
          "/tmp",
          "-v",
          "#{@fixtures}/mqtt-lens.toml:/etc/mqtt-lens/mqtt-lens.toml:ro",
          "-v",
          "#{@fixtures}/secrets:/run/secrets/mqtt-lens:ro",
          "-e",
          "PHX_SERVER=true",
          "-p",
          "127.0.0.1::9090",
          tag
        ])

      on_exit(fn -> docker(["rm", "-f", name]) end)

      {port_out, 0} = docker(["port", name, "9090/tcp"])

      port =
        port_out
        |> String.trim()
        |> String.split("\n")
        |> hd()
        |> String.split(":")
        |> List.last()

      assert wait_health(port, 60),
             "no 200 from /healthz; logs:\n" <> elem(docker(["logs", name]), 0)

      {running, 0} = docker(["inspect", "-f", "{{.State.Running}}", name])
      assert String.trim(running) == "true"
    end
  end

  defp wait_health(_port, 0), do: false

  defp wait_health(port, n) do
    args = ["-s", "--max-time", "2", "-w", "\n%{http_code}", "http://127.0.0.1:#{port}/healthz"]
    {out, rc} = System.cmd("curl", args, stderr_to_stdout: true)

    if rc == 0 and String.ends_with?(String.trim(out), "200") and out =~ "ok" do
      true
    else
      Process.sleep(1000)
      wait_health(port, n - 1)
    end
  end
end
