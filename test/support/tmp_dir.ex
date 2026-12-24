defmodule MqttLens.TestTmpDir do
  @moduledoc """
  Test support for folders in `System.tmp_dir!/0` (ml-7t1).

  `System.unique_integer/1` is unique only inside one VM. Two test runs on one machine can
  get the same number, then they use the same folder and one run deletes the files of the
  other. Thus the name also has the OS pid and random bytes.
  """

  @doc """
  Make a new folder `<prefix>-<OS pid>-<random>` in `System.tmp_dir!/0` and return its path.
  Fails if the folder exists. The caller deletes the folder.
  """
  def make!(prefix) do
    random = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    dir = Path.join(System.tmp_dir!(), "#{prefix}-#{System.pid()}-#{random}")
    File.mkdir!(dir)
    dir
  end
end
