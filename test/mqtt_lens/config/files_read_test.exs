defmodule MqttLens.Config.FilesReadTest do
  @moduledoc """
  File type and size rules of `MqttLens.Config.Files` (ml-mna.10, ml-mna.2.6).

  Specs: features/broker-ingest.md "The `mqtt_password` entry",
  architecture/deployment.md "Configuration and secrets".

  Contract under test:

    * `Files.read/1` and `Files.read_in/2` return `{:ok, binary}` only for a regular file
      or for a symlink (also a chain of symlinks) to a regular file. The content is exact.
    * A FIFO, a socket, a device, a directory, a broken symlink or a missing file gives
      `{:error, reason}` with an atom, at once. A FIFO never blocks the caller.
    * The limit is 1 MiB (1 048 576 bytes). A file of exactly this size loads. A larger file
      gives `{:error, reason}`, and the caller never holds more than about this limit. The
      size that the file system reports is not sufficient: a file can report 0 bytes and
      have more (procfs), and a file can grow after the size check.

  The settings file, all secret files and the CA file of the broker use this module.

  Safety of the tests:

    * Each read runs in its own process with a time limit and a max heap size that counts the
      shared binaries. A read of a too large file ends this process, not the VM.
    * A read of a FIFO that blocks holds a thread and the file server of the VM, and
      `Process.exit/2` does not free them. Thus `with_fifo/2` starts a shell before the read.
      The shell opens the FIFO for read and write when the port closes, also when the test
      process ends. This frees the blocked read.
    * `/dev/zero` has no end. A test reads it only after `/dev/null` gave an error.

  Not async: a FIFO read that blocks stops all other file work of the VM.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Config.Files

  @moduletag :tmp_dir

  @limit 1_048_576
  @time_limit_ms 5_000
  # The limit, one more byte, and room for the parts of a read in chunks.
  @max_heap_bytes 8 * 1_048_576
  @proc_file "/proc/kallsyms"

  # The two functions, with the same arguments, so each rule is tested for both.
  @readers [:read, :read_in]

  defp call(:read, path), do: Files.read(path)
  defp call(:read_in, path), do: Files.read_in(Path.dirname(path), Path.basename(path))

  # Returns {:returned, result}, :time_limit or :memory_limit.
  defp run(reader, path) do
    parent = self()
    tag = make_ref()

    max_heap = %{
      size: div(@max_heap_bytes, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }

    {pid, ref} =
      :erlang.spawn_opt(fn -> send(parent, {tag, call(reader, path)}) end, [
        :monitor,
        max_heap_size: max_heap
      ])

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        {:returned, result}

      {:DOWN, ^ref, :process, ^pid, :killed} ->
        :memory_limit

      {:DOWN, ^ref, :process, ^pid, reason} ->
        flunk("the read raised: #{inspect(reason, limit: 10)}")
    after
      @time_limit_ms ->
        Process.exit(pid, :kill)
        :time_limit
    end
  end

  defp assert_error(reader, path) do
    case run(reader, path) do
      {:returned, {:error, reason}} ->
        assert is_atom(reason) and reason not in [nil, true, false]
        reason

      {:returned, {:ok, content}} ->
        flunk("Files.#{reader} accepts #{path} (#{byte_size(content)} bytes)")

      {:returned, other} ->
        flunk("Files.#{reader} returns #{inspect(other, limit: 5, printable_limit: 50)}")

      :time_limit ->
        flunk("Files.#{reader} blocks on #{path} for more than #{@time_limit_ms} ms")

      :memory_limit ->
        flunk("Files.#{reader} reads more than the limit of #{path} into memory")
    end
  end

  # Compares sizes first, so a failure does not print 1 MiB.
  defp assert_content(reader, path, expected) do
    assert {:returned, {:ok, content}} = run(reader, path)
    assert is_binary(content)
    assert byte_size(content) == byte_size(expected)
    assert content == expected, "Files.#{reader} changes the content"
  end

  defp write(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  defp symlink(dir, name, target) do
    path = Path.join(dir, name)
    File.ln_s!(target, path)
    path
  end

  # Makes a FIFO and calls `fun` with its path. See "Safety of the tests".
  defp with_fifo(dir, fun) do
    path = Path.join(dir, "fifo")
    {_, 0} = System.cmd("mkfifo", [path], stderr_to_stdout: true)
    assert File.stat!(path).type == :other

    script = ~S(read -r _; exec 3<>"$0"; sleep 0.2)
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", script, path]])

    try do
      fun.(path)
    after
      Port.close(port)
    end
  end

  for reader <- @readers do
    describe "criterion 1: Files.#{reader} reads a regular file" do
      @reader reader

      test "the content is exact", %{tmp_dir: dir} do
        content = "line 1\r\nline 2\n\0" <> <<0xFF, 0xC3>> <> " \n"
        assert_content(@reader, write(dir, "file", content), content)
      end

      test "an empty file gives an empty binary", %{tmp_dir: dir} do
        assert_content(@reader, write(dir, "empty", ""), "")
      end

      test "a symlink to a regular file loads", %{tmp_dir: dir} do
        write(dir, "target", "content")
        assert_content(@reader, symlink(dir, "link", "target"), "content")
      end

      # The layout of a Kubernetes volume: name -> ..data/name, ..data -> ..<time>.
      test "a chain of symlinks to a regular file loads", %{tmp_dir: dir} do
        File.mkdir!(Path.join(dir, "..2026_01_01"))
        write(dir, "..2026_01_01/secret", "content")
        symlink(dir, "..data", "..2026_01_01")
        assert_content(@reader, symlink(dir, "secret", "..data/secret"), "content")
      end
    end

    describe "criterion 1: Files.#{reader} refuses all other types" do
      @reader reader

      test "a FIFO gives an error at once", %{tmp_dir: dir} do
        with_fifo(dir, fn fifo -> assert_error(@reader, fifo) end)
      end

      test "a symlink to a FIFO gives an error at once", %{tmp_dir: dir} do
        with_fifo(dir, fn _fifo -> assert_error(@reader, symlink(dir, "link", "fifo")) end)
      end

      test "a symlink to a device gives an error", %{tmp_dir: dir} do
        assert File.stat!("/dev/null").type == :device
        assert_error(@reader, symlink(dir, "null", "/dev/null"))
        # Only when the line above passes: this device has no end.
        assert_error(@reader, symlink(dir, "zero", "/dev/zero"))
      end

      test "a socket gives an error", %{tmp_dir: dir} do
        # The path of a socket has at most 107 bytes, so bind to a short relative path.
        random = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
        short = "tmp/s-#{System.pid()}-#{random}"
        on_exit(fn -> File.rm(short) end)

        {:ok, socket} = :gen_tcp.listen(0, [:local, ifaddr: {:local, short}])
        path = Path.join(dir, "socket")
        File.rename!(short, path)
        assert File.stat!(path).type == :other

        assert_error(@reader, path)
        :gen_tcp.close(socket)
      end

      test "a directory and a symlink to a directory give an error", %{tmp_dir: dir} do
        File.mkdir!(Path.join(dir, "sub"))
        assert_error(@reader, Path.join(dir, "sub"))
        assert_error(@reader, symlink(dir, "link", "sub"))
      end

      test "a missing file, a broken symlink and a symlink loop give an error",
           %{tmp_dir: dir} do
        assert assert_error(@reader, Path.join(dir, "missing")) == :enoent
        assert assert_error(@reader, symlink(dir, "broken", "missing")) == :enoent
        assert_error(@reader, symlink(dir, "loop", "loop"))
      end
    end

    describe "criterion 2: Files.#{reader} has a limit of 1 MiB" do
      @reader reader

      test "a file of exactly 1 MiB loads with its full content", %{tmp_dir: dir} do
        content = String.duplicate("0123456789abcde\n", div(@limit, 16))
        assert byte_size(content) == @limit
        assert_content(@reader, write(dir, "exact", content), content)
      end

      test "a file of 1 MiB and 1 byte gives an error", %{tmp_dir: dir} do
        path = write(dir, "large", String.duplicate("a", @limit + 1))
        assert_error(@reader, path)
        assert_error(@reader, symlink(dir, "link", "large"))
      end

      test "a much larger file gives an error and is not read into memory", %{tmp_dir: dir} do
        path = write(dir, "sparse", "")

        # A sparse file of 64 MiB: it uses no disk space.
        {:ok, :ok} =
          File.open(path, [:read, :write], fn device ->
            {:ok, _} = :file.position(device, 64 * @limit)
            :file.truncate(device)
          end)

        assert File.stat!(path).size == 64 * @limit
        assert_error(@reader, path)
      end

      # A check of the reported size only is not sufficient.
      test "a file that reports 0 bytes and has more than 1 MiB gives an error" do
        stat = File.stat!(@proc_file)
        assert {stat.type, stat.size} == {:regular, 0}

        {:ok, start} = File.open(@proc_file, [:read, :binary], &IO.binread(&1, @limit + 1))
        assert byte_size(start) > @limit, "#{@proc_file} is too small for this test"

        assert_error(@reader, @proc_file)
      end
    end
  end
end
