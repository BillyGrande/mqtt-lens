defmodule MqttLens.TestAuditLogEvents do
  @moduledoc """
  A `:logger` handler that sends each log event to one test process (ml-orl.4).

  The event is the one that the usual handlers get, thus after `MqttLens.LogFilter`.
  """

  @doc "Add the handler for the calling process. Only one test at a time can use it."
  def attach, do: :ok = :logger.add_handler(__MODULE__, __MODULE__, %{config: %{pid: self()}})

  def detach, do: :logger.remove_handler(__MODULE__)

  @doc "The text of the message of an event."
  def text(%{msg: {:string, text}}), do: IO.chardata_to_string(text)
  def text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  def text(%{msg: {format, args}}),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()

  @doc "All parts of an event as text, also the metadata."
  def dump(event),
    do: text(event) <> "\n" <> inspect(event, limit: :infinity, printable_limit: :infinity)

  @doc false
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log_event, event})
end
