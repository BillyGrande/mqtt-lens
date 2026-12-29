defmodule MqttLens.ConfigPublishWarningTest do
  @moduledoc """
  The `INSECURE:` warning of an anonymous send connection (ml-orl.3, criterion 2).

  Spec: features/publish.md, P2.5; architecture/observability.md (event `publish_anonymous`).
  The application logs it one time at each start, from the maps `:publish` and `:broker` of the
  app env. The text is fixed and has no config value. There are two texts: with TLS to the
  broker and without it.

  The tests start the application with no `Broker` and no real broker. This is a test build, so
  the start does not stop (P2.7, `MqttLens.ConfigPublishStopTest`).

  Not async: the tests stop and start the application.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import MqttLens.PublishSettings, only: [settings: 2, write_secrets!: 2, put: 4]

  alias MqttLens.Config.Broker
  alias MqttLens.Config.Publish
  alias MqttLens.TestApp

  @moduletag :tmp_dir

  # Metadata that the Logger adds to each entry.
  @logger_meta_keys [:time, :pid, :gl, :mfa, :file, :line, :domain, :application]

  defmodule Probe do
    @moduledoc false
    def log(event, %{config: %{test_pid: pid}}), do: send(pid, {:probe, event})
  end

  # Starts the application one time. Returns the log events `publish_anonymous`.
  defp start_events(settings, dir, load \\ &Publish.load_past_stop!/2) do
    env = [
      publish: load.(settings, dir),
      broker: Broker.load!(settings, dir),
      start_broker: false
    ]

    :ok = :logger.add_handler(:publish_probe, Probe, %{config: %{test_pid: self()}})

    log =
      try do
        capture_log(fn ->
          old = TestApp.restart_app(env)
          :logger.remove_handler(:publish_probe)
          TestApp.restore_app(old)
        end)
      after
        :logger.remove_handler(:publish_probe)
      end

    for {name, value} <- MqttLens.PublishSettings.secrets() do
      refute log =~ value, "the log has the content of #{name}"
    end

    for event <- received(), event.meta[:event] == :publish_anonymous, do: event
  end

  defp received do
    receive do
      {:probe, event} -> [event | received()]
    after
      0 -> []
    end
  end

  defp text(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)

  defp tls(settings, value), do: put(settings, "broker", "tls", value)

  test "with TLS: one warning, and the checks of the app are the only control", %{tmp_dir: dir} do
    write_secrets!(dir, :option_a)

    assert [event] = :option_a |> settings(dir) |> tls(true) |> start_events(dir)
    assert event.level == :warning
    assert Map.keys(event.meta) -- @logger_meta_keys == [:event]

    text = text(event)
    assert String.starts_with?(text, "INSECURE:")
    assert text =~ ~r/\bonly control\b/
    refute text =~ ~r/encrypted/i
  end

  test "without TLS: one warning that also names the missing encryption", %{tmp_dir: dir} do
    write_secrets!(dir, :option_a)

    assert [event] = :option_a |> settings(dir) |> tls(false) |> start_events(dir)
    assert event.level == :warning
    assert Map.keys(event.meta) -- @logger_meta_keys == [:event]

    text = text(event)
    assert String.starts_with?(text, "INSECURE:")
    assert text =~ ~r/\bonly control\b/
    assert text =~ ~r/\bnot encrypted\b/
    assert text =~ ~r/\bread and change\b/
  end

  test "the two texts are fixed and have no config value", %{tmp_dir: dir} do
    write_secrets!(dir, :option_a)

    for tls <- [true, false] do
      first = :option_a |> settings(dir) |> tls(tls)

      second =
        first
        |> put("broker", "host", "10.1.2.3")
        |> put("broker", "client_id", "other-read-id")
        |> put("publish", "client_id", "other-send-id")
        |> put("publish", "allowed_topics", ["other/topic"])

      assert [one] = start_events(first, dir)
      assert [two] = start_events(second, dir)
      assert text(one) == text(two)

      for value <- ["broker.example.org", "lens-read", "lab/test"], do: refute(text(one) =~ value)
    end
  end

  test "option B and sending off give no such warning", %{tmp_dir: dir} do
    a_dir = Path.join(dir, "a")
    b_dir = Path.join(dir, "b")
    Enum.each([a_dir, b_dir], &File.mkdir!/1)
    write_secrets!(a_dir, :option_a)
    write_secrets!(b_dir, :option_b)

    assert start_events(settings(:option_b, b_dir), b_dir) == []

    off = :option_a |> settings(a_dir) |> put("publish", "enabled", false)
    assert start_events(off, a_dir, &Publish.load!/2) == []
  end
end
