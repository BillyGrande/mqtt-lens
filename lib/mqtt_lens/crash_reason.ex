defmodule MqttLens.CrashReason do
  @moduledoc """
  The reason rule for `format_status/1` of the processes that hold topics and payloads (T17).

  The class of a `{class, list}` reason stays visible. An item of the list stays only if it
  is a stack frame with an arity (or an argument list, which becomes its arity) and a safe
  location: only `:file` with a charlist and `:line` with an integer. Each other item becomes
  `:redacted`.

  `format/1` must not raise: OTP then reports the status with no change.
  """

  @spec format(term()) :: term()
  def format({class, list}) when is_list(list), do: {class(class), items(list)}
  def format(reason) when is_atom(reason), do: reason
  def format(_other), do: :redacted

  defp class(class) when is_atom(class), do: class
  defp class(%{__exception__: true, __struct__: module}), do: module
  defp class(_other), do: :redacted

  # The list can have a tail that is not a list.
  defp items([item | rest]), do: [item(item) | items(rest)]
  defp items([]), do: []
  defp items(_tail), do: [:redacted]

  defp item({module, function, args, location}) when is_atom(module) and is_atom(function) do
    arity = arity(args)

    if arity && safe_location?(location),
      do: {module, function, arity, location},
      else: :redacted
  end

  defp item(_other), do: :redacted

  defp arity(arity) when is_integer(arity) and arity >= 0, do: arity

  defp arity(args) when is_list(args) do
    if not List.improper?(args), do: length(args)
  end

  defp arity(_other), do: nil

  defp safe_location?([]), do: true

  defp safe_location?([{:file, file} | rest]),
    do: :io_lib.char_list(file) and safe_location?(rest)

  defp safe_location?([{:line, line} | rest]),
    do: is_integer(line) and safe_location?(rest)

  defp safe_location?(_other), do: false
end
