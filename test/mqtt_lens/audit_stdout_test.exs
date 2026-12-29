defmodule MqttLens.AuditStdoutTest do
  @moduledoc """
  `MqttLens.Audit` with its default device and the real standard output of an Erlang VM
  (ml-orl.4, criteria 2 and 3). The interface is in `MqttLens.AuditTest`.

  Each test starts a new VM with `elixir`. Its standard output is a pipe, as in the release
  image, or a device that is full. The VM has the locale `C`: Erlang then writes a character
  above U+00FF as `\\x{...}`, which is not JSON. Thus the line must not depend on the locale.

  Spec: features/publish.md (P6.5, P6.6).
  """
  use ExUnit.Case, async: false

  alias MqttLens.TestTmpDir

  @sub "user-\u200B\u2028é⟨😀\n\"x"
  @topic "lab/größe/Θ/set"

  # The start of each script. `note` writes to a file, because standard output is under test.
  @prelude ~S"""
  alias MqttLens.Audit
  [dir] = System.argv()
  note = fn name, value -> File.write!(Path.join(dir, name), inspect(value) <> "\n", [:append]) end
  {:ok, _} = Audit.start_link(secret_key_base: String.duplicate("audit-stdout-secret-", 4))

  fields = fn ->
    %{
      send_id: Audit.new_send_id(),
      sub: "user-\u200B\u2028é⟨😀\n\"x",
      session_ref: "a1b2c3d4e5f60718",
      roles: ["lab-tester"],
      topic: "lab/größe/Θ/set",
      payload: "SECRET_PAYLOAD-au-5c5c",
      stage: :confirm,
      anonymous: false,
      result: :sent,
      reason: nil
    }
  end

  start = fn ->
    {us, result} = :timer.tc(fn -> Audit.publish_start(fields.()) end)
    {div(us, 1000), result}
  end

  # Not each script uses it.
  _ = start

  """

  # A pipe with no reader until the file "read" exists, or at most 60 s. The script makes the
  # file, or the shell when the script ends.
  @late_reader ~S"""
  | {
    n=0
    while [ ! -e "$4/read" ] && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
    cat >"$4/out"
  }
  """

  setup do
    dir = TestTmpDir.make!("audit-stdout")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Runs the script. `sink` is shell text after the command: a pipe or a redirection. In it, $4
  # is the folder of the test.
  defp run(dir, script, sink) do
    file = Path.join(dir, "script.exs")
    File.write!(file, @prelude <> script)
    ebin = Path.join([Mix.Project.build_path(), "lib", "*", "ebin"])

    {_, status} =
      System.cmd(
        "sh",
        ["-c", ~s({ "$1" -pa "$2" "$3" "$4" 2>"$4/stderr"; : >"$4/read"; } ) <> sink, "sh"] ++
          [System.find_executable("elixir"), ebin, file, dir],
        env: [{"LC_ALL", "C"}, {"ELIXIR_ERL_OPTIONS", nil}]
      )

    {status, File.read!(Path.join(dir, "stderr"))}
  end

  defp notes(dir, name) do
    case File.read(Path.join(dir, name)) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true),
            do: line |> Code.eval_string() |> elem(0)

      {:error, :enoent} ->
        flunk("the script wrote no #{name}:\n" <> File.read!(Path.join(dir, "stderr")))
    end
  end

  test "each event is one JSON line in the pipe, with the exact values", %{dir: dir} do
    run(
      dir,
      """
      note.("results", Audit.publish_start(fields.()))
      note.("results", Audit.publish_result(fields.()))
      """,
      ~s(| cat >"$4/out")
    )

    assert notes(dir, "results") == [:ok, :ok]

    out = File.read!(Path.join(dir, "out"))
    assert String.ends_with?(out, "\n")
    lines = out |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    assert Enum.map(lines, & &1["event"]) == ["publish_start", "publish_result"]
    for line <- lines, do: assert({line["sub"], line["topic"]} == {@sub, @topic})
    refute out =~ "SECRET_PAYLOAD"
  end

  test "a pipe that nobody reads gives an error in 1 s, and later the writer works", %{dir: dir} do
    run(
      dir,
      """
      spawn(fn -> IO.write(:user, String.duplicate("x", 1_000_000) <> "\\n") end)
      Process.sleep(200)
      for _ <- 1..5, do: note.("blocked", start.())
      File.write!(Path.join(dir, "read"), "")

      Enum.reduce_while(1..10, nil, fn _, _ ->
        case start.() do
          {_ms, :ok} -> {:halt, note.("after", :ok)}
          _error -> {:cont, Process.sleep(100)}
        end
      end)

      # Time for the log lines that waited.
      Process.sleep(500)
      """,
      @late_reader
    )

    blocked = notes(dir, "blocked")
    assert length(blocked) == 5

    for {ms, result} <- blocked do
      assert result == {:error, :audit_failed}
      assert ms < 2_000
    end

    assert notes(dir, "after") == [:ok]

    out = File.read!(Path.join(dir, "out"))
    audit_lines = for "{" <> _ = line <- String.split(out, "\n"), do: line
    assert audit_lines != []
    for line <- audit_lines, do: assert(%{"event" => "publish_start"} = JSON.decode!(line))
    assert out =~ ~r/publish_audit_failed send_id=[0-9a-f]{32} line=start/
    refute out =~ "SECRET_PAYLOAD"
  end

  @tag skip: not File.exists?("/dev/full")
  test "a standard output that is full gives an error each time", %{dir: dir} do
    {_status, stderr} =
      run(dir, ~S|for _ <- 1..3, do: note.("results", start.())|, ">/dev/full")

    results = notes(dir, "results")
    assert length(results) == 3

    for {ms, result} <- results do
      assert result == {:error, :audit_failed}
      assert ms < 2_000
    end

    refute stderr =~ "SECRET_PAYLOAD"
  end
end
