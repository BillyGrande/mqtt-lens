defmodule MqttLens.Config.Files do
  @moduledoc """
  File reads for `MqttLens.Config`. Sobelow ignores this module only. It holds
  no other logic. All paths come from operator config, never from a request.

  A read accepts only a regular file, or a symlink to a regular file, of at
  most 1 MiB. The type check comes before the open, and the operator who
  controls the paths can replace the file between the two.
  """

  @doc "Read a regular file of at most 1 MiB. Return `{:ok, binary}` or `{:error, reason}`."
  @spec read(Path.t()) :: {:ok, binary()} | {:error, File.posix()}
  def read(path) do
    # The type check is first: the open of a FIFO blocks.
    case File.stat(path) do
      {:ok, %{type: :regular}} -> read_at_most_1_mib(path)
      {:ok, %{type: :directory}} -> {:error, :eisdir}
      {:ok, _} -> {:error, :einval}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Read the file `name` in the directory `dir`, with the rules of `read/1`."
  @spec read_in(Path.t(), Path.t()) :: {:ok, binary()} | {:error, File.posix()}
  def read_in(dir, name), do: read(Path.join(dir, name))

  @doc "Return true when `dir` is a directory."
  @spec dir?(Path.t()) :: boolean()
  def dir?(dir), do: File.dir?(dir)

  # Reads one byte more than the limit, so the size that the file system reports
  # is not trusted.
  defp read_at_most_1_mib(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 1_048_577)) do
      {:ok, :eof} -> {:ok, ""}
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, content} when byte_size(content) > 1_048_576 -> {:error, :efbig}
      result -> result
    end
  end
end
