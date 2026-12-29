defmodule MqttLens.CoverageScriptTest do
  # Contract of scripts/ci/coverage.sh (ml-1qx.2, criterion 4):
  #   scripts/ci/coverage.sh [REPORT]
  # With REPORT: it reads the text summary of `mix test --cover` from the file REPORT.
  #   It does not run mix.
  # Without REPORT: it runs `mix test --cover` (the first `mix` on PATH) and reads its
  #   output. When mix test fails (exit not 0), the script fails.
  # The summary rows have the form `|    100.00% | MqttLens.Authz.Topic   |`.
  # Exit 0 only when each of MqttLens.Authz, MqttLens.Authz.Scope, MqttLens.Authz.Role,
  # MqttLens.Authz.Topic, MqttLens.Display (ml-dek.1), the Auth modules (ml-afc.10, the
  # list @auth), the LiveView modules (ml-dek.9, the list @live) and the modules of sending
  # (ml-orl.7, the list @publish) has a row with 100.00%.
  # A module below 100% or without a row (missing from the report) fails (exit not 0), and
  # the output names it.
  # Spec: features/authorization.md, architecture/testing.md.
  # Tasks: ml-1qx.2, ml-afc.10, ml-dek.9, ml-orl.7.
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/ci/coverage.sh", __DIR__)
  @makefile Path.expand("../../Makefile", __DIR__)

  @authz ["MqttLens.Authz", "MqttLens.Authz.Scope", "MqttLens.Authz.Role", "MqttLens.Authz.Topic"]
  # ml-dek.1 criterion 9: the gate also checks MqttLens.Display.
  # ml-afc.10 criterion 10: the gate also checks the Auth modules.
  @auth [
    "MqttLens.Auth.Sessions",
    "MqttLens.Auth.Flows",
    "MqttLens.Auth.Oidc",
    "MqttLens.Config.Oidc",
    "MqttLensWeb.Auth",
    "MqttLensWeb.AuthController"
  ]
  # ml-dek.9 criterion 1: the gate also checks the LiveView modules of M6.
  # ml-y05.35.2.2: also TopicTreeCache, because a shared tree must have the access of the page.
  @live [
    "MqttLensWeb.LiveEvents",
    "MqttLensWeb.TopicTree",
    "MqttLensWeb.TopicTreeCache",
    "MqttLensWeb.LiveLimits"
  ]
  # ml-orl.7: the gate also checks the modules on the way of a send.
  @publish [
    "MqttLens.Authz.PublishScope",
    "MqttLens.Audit",
    "MqttLens.Publish",
    "MqttLens.Publish.Limits",
    "MqttLens.Publisher",
    "MqttLens.Publisher.Client",
    "MqttLens.Publisher.Client.Emqtt",
    "MqttLens.Broker.Connection"
  ]
  @modules @authz ++ ["MqttLens.Display"] ++ @auth ++ @live ++ @publish

  setup do
    dir = MqttLens.TestTmpDir.make!("coverage")
    File.mkdir_p!(Path.join(dir, "bin"))
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp row({percent, module}) do
    "| #{String.pad_leading(percent, 10)}% | #{String.pad_trailing(module, 34)} |"
  end

  # A summary in the format of `mix test --cover` (Elixir 1.20).
  defp report(rows) do
    sep = "|------------|------------------------------------|"

    Enum.join(
      [
        "Generating cover results ...",
        "",
        "| Percentage | Module" <> String.duplicate(" ", 29) <> "|",
        sep
      ] ++
        Enum.map(rows, &row/1) ++
        [
          sep,
          row({"55.00", "Total"}),
          "",
          ~s(Generated HTML coverage results in "cover" directory)
        ],
      "\n"
    ) <> "\n"
  end

  defp good_rows do
    [
      {"0.00", "MqttLensWeb.Router"},
      {"50.00", "MqttLens.Application"},
      {"80.00", "MqttLensWeb.Telemetry"}
    ] ++ Enum.map(@modules, &{"100.00", &1})
  end

  defp set(rows, module, percent) do
    Enum.map(rows, fn
      {_, ^module} -> {percent, module}
      other -> other
    end)
  end

  defp drop(rows, module), do: Enum.reject(rows, fn {_, name} -> name == module end)

  defp write_report(dir, text) do
    path = Path.join(dir, "report.txt")
    File.write!(path, text)
    path
  end

  defp run_report(dir, text) do
    System.cmd(@script, [write_report(dir, text)], stderr_to_stdout: true)
  end

  # A fake `mix` first on PATH. It logs its arguments, prints the report and exits
  # with `test_exit` when the first argument is "test".
  defp run_with_fake_mix(dir, text, test_exit) do
    report = write_report(dir, text)
    log = Path.join(dir, "mix-args.log")
    fake = Path.join([dir, "bin", "mix"])

    File.write!(fake, """
    #!/usr/bin/env bash
    printf '%s\\n' "$*" >> '#{log}'
    cat '#{report}'
    if [ "${1:-}" = "test" ]; then
      [ #{test_exit} -ne 0 ] && echo "1 test, 1 failure"
      exit #{test_exit}
    fi
    exit 0
    """)

    File.chmod!(fake, 0o755)
    path = Path.join(dir, "bin") <> ":" <> System.get_env("PATH", "")
    {out, code} = System.cmd(@script, [], stderr_to_stdout: true, env: [{"PATH", path}])
    {out, code, File.read!(log)}
  end

  test "the script exists and is executable" do
    assert File.regular?(@script)
    assert Bitwise.band(File.stat!(@script).mode, 0o111) != 0
  end

  test "make check runs the script" do
    check =
      @makefile
      |> File.read!()
      |> String.split("\n")
      |> Enum.drop_while(&(not String.starts_with?(&1, "check:")))
      |> Enum.drop(1)
      |> Enum.take_while(&String.starts_with?(&1, "\t"))

    assert Enum.any?(check, &(&1 =~ ~r{^\t(bash )?scripts/ci/coverage\.sh\s*$})),
           "the check target does not run scripts/ci/coverage.sh: #{inspect(check)}"
  end

  test "passes when all gated modules have 100%", %{dir: dir} do
    assert {_out, 0} = run_report(dir, report(good_rows()))
  end

  test "passes when the Authz rows are in another order", %{dir: dir} do
    assert {_out, 0} = run_report(dir, report(Enum.reverse(good_rows())))
  end

  for module <- @modules do
    for percent <- ["99.99", "99.00", "50.00", "0.00", "10.00"] do
      test "fails when #{module} has #{percent}%", %{dir: dir} do
        rows = set(good_rows(), unquote(module), unquote(percent))
        {out, code} = run_report(dir, report(rows))

        assert code != 0
        assert out =~ unquote(module)
      end
    end

    test "fails when #{module} is missing from the report", %{dir: dir} do
      {out, code} = run_report(dir, report(drop(good_rows(), unquote(module))))

      assert code != 0
      assert out =~ unquote(module)
    end

    # A look-alike row must not count for the module: the name match is exact.
    test "fails when only look-alike rows of #{module} have 100%", %{dir: dir} do
      module = unquote(module)

      rows =
        drop(good_rows(), module) ++
          [
            {"100.00", module <> "Examples"},
            {"100.00", module <> ".Sub"},
            {"100.00", "Elixir." <> module},
            {"100.00", "X" <> module}
          ]

      {out, code} = run_report(dir, report(rows))

      assert code != 0
      assert out =~ module
    end
  end

  test "fails when all gated modules are missing", %{dir: dir} do
    {_out, code} = run_report(dir, report(Enum.reduce(@modules, good_rows(), &drop(&2, &1))))
    assert code != 0
  end

  test "fails for an empty report", %{dir: dir} do
    {_out, code} = run_report(dir, "")
    assert code != 0
  end

  test "fails when the report file does not exist", %{dir: dir} do
    {_out, code} =
      System.cmd(@script, [Path.join(dir, "no-such-report.txt")], stderr_to_stdout: true)

    assert code != 0
  end

  test "fails when the 100% is not in the percentage column", %{dir: dir} do
    rows = drop(good_rows(), "MqttLens.Authz.Role")
    text = report(rows) <> "| 0.00% | MqttLens.Authz.Role 100.00% |\n"

    {_out, code} = run_report(dir, text)
    assert code != 0
  end

  describe "without a report file" do
    test "runs mix test --cover and passes on a 100% report", %{dir: dir} do
      {out, code, log} = run_with_fake_mix(dir, report(good_rows()), 0)

      assert code == 0, out
      assert log =~ ~r/^test( |$)/m
      assert log =~ "--cover"
    end

    test "fails when a module is below 100%", %{dir: dir} do
      rows = set(good_rows(), "MqttLens.Authz.Scope", "95.00")
      {out, code, _log} = run_with_fake_mix(dir, report(rows), 0)

      assert code != 0
      assert out =~ "MqttLens.Authz.Scope"
    end

    test "fails when a module is missing", %{dir: dir} do
      {out, code, _log} = run_with_fake_mix(dir, report(drop(good_rows(), "MqttLens.Authz")), 0)

      assert code != 0
      assert out =~ "MqttLens.Authz"
    end

    test "fails when mix test fails, also with a 100% report", %{dir: dir} do
      {_out, code, _log} = run_with_fake_mix(dir, report(good_rows()), 2)
      assert code != 0
    end
  end
end
