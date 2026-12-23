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
  #
  # Very high open-file limit (ml-4by): the BEAM sizes its port table from the limit.
  # With 1 GiB of memory and nofile 1073741816 the release must still start (without the
  # fix: exit 137, OOMKilled). The default ERL_MAX_PORTS is 65536; a value of the user wins.
  use ExUnit.Case, async: false

  @moduletag :docker
  @moduletag timeout: 900_000

  @root Path.expand("../../..", __DIR__)
  @check Path.join(@root, "scripts/ci/image-check.sh")
  @fixtures Path.join(@root, "test/support/image")
  @base "alpine:3.20"

  # The limits of the failure: 1 GiB as in the chart, and the nofile limit of the report.
  @high_nofile [
    "--memory=1g",
    "--memory-swap=1g",
    "--ulimit",
    "nofile=1073741816:1073741816"
  ]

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

  describe "very high open-file limit with 1 GiB of memory (ml-4by)" do
    test "the server starts, is not OOMKilled, and answers /healthz" do
      tag = build_image()
      name = "mlimg-nofile-#{System.unique_integer([:positive])}"
      on_exit(fn -> docker(["rm", "-f", name]) end)

      args =
        ["run", "-d", "--name", name, "--read-only", "--tmpfs", "/tmp"] ++
          @high_nofile ++
          [
            "-v",
            "#{@fixtures}/mqtt-lens.toml:/etc/mqtt-lens/mqtt-lens.toml:ro",
            "-v",
            "#{@fixtures}/secrets:/run/secrets/mqtt-lens:ro",
            "-e",
            "PHX_SERVER=true",
            "-p",
            "127.0.0.1::9090",
            tag
          ]

      {out, rc} = docker(args)
      assert rc == 0, "docker run failed:\n#{out}"

      healthy = wait_health_while_running(name, 60)

      {state, 0} =
        docker([
          "inspect",
          "-f",
          "running={{.State.Running}} oom={{.State.OOMKilled}} exit={{.State.ExitCode}}",
          name
        ])

      assert healthy and String.trim(state) == "running=true oom=false exit=0",
             "healthy=#{healthy} #{String.trim(state)}; logs:\n" <>
               elem(docker(["logs", name]), 0)
    end

    test "the port table has the default of 65536 ports" do
      tag = build_image()
      assert port_limit(tag, []) == {"65536", 0}
    end

    test "a value of the user for ERL_MAX_PORTS wins" do
      tag = build_image()
      assert port_limit(tag, ["-e", "ERL_MAX_PORTS=4096"]) == {"4096", 0}
    end
  end

  defp build_image do
    tag = "mqtt-lens-test:#{System.unique_integer([:positive])}"
    {out, rc} = docker(["build", "-t", tag, @root])
    assert rc == 0, "docker build failed:\n#{out}"
    on_exit(fn -> docker(["rmi", "-f", tag]) end)
    tag
  end

  # The port limit of the VM in the image, as {last output line, exit status}.
  defp port_limit(tag, extra) do
    name = "mlimg-ports-#{System.unique_integer([:positive])}"
    on_exit(fn -> docker(["rm", "-f", name]) end)

    args =
      ["run", "--rm", "--name", name] ++
        @high_nofile ++
        extra ++
        [
          # eval loads runtime.exs, so it needs the config file and the secrets.
          "-v",
          "#{@fixtures}/mqtt-lens.toml:/etc/mqtt-lens/mqtt-lens.toml:ro",
          "-v",
          "#{@fixtures}/secrets:/run/secrets/mqtt-lens:ro",
          "--entrypoint",
          "/app/bin/mqtt_lens",
          tag,
          "eval",
          "IO.puts(:erlang.system_info(:port_limit))"
        ]

    {out, rc} = docker(args)
    {out |> String.trim() |> String.split("\n") |> List.last(), rc}
  end

  # As wait_health/2, but stops as soon as the container has exited.
  defp wait_health_while_running(_name, 0), do: false

  defp wait_health_while_running(name, n) do
    {running, 0} = docker(["inspect", "-f", "{{.State.Running}}", name])

    cond do
      String.trim(running) != "true" ->
        false

      wait_health(published_port(name), 1) ->
        true

      true ->
        wait_health_while_running(name, n - 1)
    end
  end

  defp published_port(name) do
    {out, _} = docker(["port", name, "9090/tcp"])
    out |> String.trim() |> String.split("\n") |> hd() |> String.split(":") |> List.last()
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
