defmodule MqttLens.Image.PublishStopTest do
  @moduledoc """
  The release image does not start with `publish.enabled = true` (ml-orl.3, criterion 3).
  Tag `:docker`: run with `mix test --only docker` (`make integration`).

  Spec: features/publish.md, P2.7.

  Contract of `scripts/ci/image-check.sh <image>` for an image with `/app/lib/mqtt_lens-*`, the
  release of the app:

    * It starts the image with the usual entrypoint and command, and with a complete config that
      has `publish.enabled = true`. It gives the config at `/etc/mqtt-lens/mqtt-lens.toml` or in
      `MQTT_LENS_CONFIG`.
    * It accepts the image only when the container stops with a status that is not 0 **and** the
      output has the text `publish.enabled = true is not available`. A stop for a different
      reason, for example a missing file, shows nothing about the stop of sending.
    * A container that still runs after a time limit is a failure. The script removes it. The
      script ends in less than 120 s.
    * A failure has the word `publish` on the output and a status that is not 0.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublishSettings, only: [settings: 2, write_secrets!: 2, to_toml: 1]

  @moduletag :docker
  @moduletag timeout: 900_000

  @root Path.expand("../../..", __DIR__)
  @check Path.join(@root, "scripts/ci/image-check.sh")
  @stop "publish.enabled = true is not available"

  defp docker(args), do: System.cmd("docker", args, stderr_to_stdout: true)

  defp tmp_dir! do
    dir = MqttLens.TestTmpDir.make!("img-publish")
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  describe "image-check.sh" do
    # A small image that is correct for all other checks. Its release script does `on_true` when
    # the config has `enabled = true` in the table [publish].
    defp fixture!(on_true) do
      dir = tmp_dir!()
      for app <- ["mqtt_lens-0.0.0", "emqtt-0.0.0"], do: File.mkdir_p!("#{dir}/lib/#{app}/ebin")

      File.write!(
        "#{dir}/lib/mqtt_lens-0.0.0/ebin/mqtt_lens.app",
        "{application,mqtt_lens,[]}.\n"
      )

      # The check of the emqtt patch looks for this name in the module.
      File.write!("#{dir}/lib/emqtt-0.0.0/ebin/emqtt_frame.beam", "in_order_user_properties")

      File.write!("#{dir}/mqtt_lens", """
      #!/bin/sh
      conf="${MQTT_LENS_CONFIG:-/etc/mqtt-lens/mqtt-lens.toml}"
      [ -r "$conf" ] || { echo "config file $conf cannot be read" >&2; exit 1; }
      if awk '/^\\[/ { p = ($0 == "[publish]") } p && /^enabled *= *true/ { f = 1 } END { exit !f }' "$conf"
      then
        #{on_true}
      fi
      exit 0
      """)

      File.write!("#{dir}/Dockerfile", """
      FROM alpine:3.20
      COPY --chmod=755 mqtt_lens /app/bin/mqtt_lens
      COPY lib /app/lib
      USER 65532:65532
      ENTRYPOINT ["/app/bin/mqtt_lens"]
      CMD ["start"]
      """)

      tag = "mlimg-publish:#{System.unique_integer([:positive])}"
      {out, status} = docker(["build", "-q", "-t", tag, dir])
      assert status == 0, out
      on_exit(fn -> docker(["rmi", "-f", tag]) end)
      tag
    end

    defp check(tag), do: System.cmd(@check, [tag], stderr_to_stdout: true)

    test "accepts an image that stops with the text of the stop" do
      {out, status} = check(fixture!(~s(echo "  - #{@stop}" >&2; exit 1)))
      assert status == 0, out
    end

    for {name, on_true} <- [
          {"starts and ends with no error", "exit 0"},
          {"stops for a different reason", ~s(echo "  - broker.host is missing" >&2; exit 1)},
          {"has the text of the stop but the status 0", ~s(echo "  - #{@stop}" >&2; exit 0)}
        ] do
      @on_true on_true

      test "fails for an image that #{name}" do
        {out, status} = check(fixture!(@on_true))
        assert status != 0, "image-check.sh accepts the image: #{out}"
        assert out =~ "publish"
      end
    end

    test "fails for an image that starts and runs, and removes the container" do
      tag = fixture!("exec sleep 600")
      {us, {out, status}} = :timer.tc(fn -> check(tag) end)
      assert status != 0, "image-check.sh accepts the image: #{out}"
      assert out =~ "publish"
      assert us < 120_000_000
      assert {"", 0} = docker(["ps", "-aq", "--filter", "ancestor=#{tag}"])
    end
  end

  describe "the real image" do
    # The container user (65532) must read the files.
    defp config!(settings_fun) do
      dir = tmp_dir!()
      write_secrets!(dir, :option_a)
      settings = settings_fun.(settings(:option_a, "/run/secrets/mqtt-lens"))
      File.write!("#{dir}/mqtt-lens.toml", to_toml(settings))
      File.chmod!(dir, 0o755)
      for file <- File.ls!(dir), do: File.chmod!(Path.join(dir, file), 0o644)
      dir
    end

    # `timeout` gives the status 124 for a container that runs.
    defp run(tag, dir, env, command, seconds \\ 90) do
      name = "mlimg-publish-#{System.unique_integer([:positive])}"
      on_exit(fn -> docker(["rm", "-f", name]) end)

      args =
        [
          "#{seconds}",
          "docker",
          "run",
          "--rm",
          "--name",
          name,
          "--network",
          "none",
          "--read-only"
        ] ++
          ["--tmpfs", "/tmp", "-v", "#{dir}/mqtt-lens.toml:/etc/mqtt-lens/mqtt-lens.toml:ro"] ++
          ["-v", "#{dir}:/run/secrets/mqtt-lens:ro"] ++
          Enum.flat_map(env, &["-e", &1]) ++ [tag | command]

      {out, status} = System.cmd("timeout", args, stderr_to_stdout: true)

      for {file, value} <- MqttLens.PublishSettings.secrets() do
        refute out =~ value, "the output has the content of #{file}"
      end

      {out, status}
    end

    test "passes image-check.sh, and no environment variable goes past the stop" do
      tag = "mqtt-lens-test:#{System.unique_integer([:positive])}"
      {out, status} = docker(["build", "-t", tag, @root])
      assert status == 0, "docker build failed:\n#{String.slice(out, -3_000, 3_000)}"
      on_exit(fn -> docker(["rmi", "-f", tag]) end)

      {out, status} = System.cmd(@check, [tag], stderr_to_stdout: true)
      assert status == 0, out

      on = config!(& &1)

      for env <- [
            [],
            ["PHX_SERVER=true"],
            ["MIX_ENV=test", "PUBLISH_PAST_STOP=true", "MQTT_LENS_PUBLISH_PAST_STOP=true"]
          ] do
        {out, status} = run(tag, on, env, ["start"])
        assert status not in [0, 124], "the image starts with #{inspect(env)}: #{out}"
        assert out =~ @stop, "#{inspect(env)}: #{out}"
      end

      # A flag of the VM that sets the value of the test build: a stop with this text or with
      # the error of Elixir for a changed compile-time value.
      flag = ["ERL_FLAGS=-mqtt_lens publish_past_stop true"]
      {out, status} = run(tag, on, flag, ["start"])
      assert status not in [0, 124], "the image starts with #{inspect(flag)}: #{out}"

      # A flag that sets the loaded config, with no loader. The start must stop for this reason
      # and for no other. Without the flag, the image runs with this config.
      off = config!(&Map.drop(&1, ["publish", "roles"]))
      {out, status} = run(tag, off, [], ["start"], 20)
      assert status == 124, "the image does not run without [publish]: #{out}"

      flag = ["ERL_FLAGS=-mqtt_lens publish \#{enabled=>true,anonymous=>true}"]
      {out, status} = run(tag, off, flag, ["start"])
      assert status not in [0, 124], "the image starts with #{inspect(flag)}: #{out}"
      assert out =~ @stop, "#{inspect(flag)}: #{out}"
    end
  end
end
