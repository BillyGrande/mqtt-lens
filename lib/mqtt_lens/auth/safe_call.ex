defmodule MqttLens.Auth.SafeCall do
  @moduledoc """
  `GenServer.call/2` for the client functions of `MqttLens.Auth.Flows` and
  `MqttLens.Auth.Sessions`.

  A failed call exits the caller, as `GenServer.call/2` does. The exit of OTP holds
  the request, and a request holds secrets or claims. Thus the new exit reason is
  one atom of a closed list that the caller of this function gives. It is an atom
  because `MqttLens.LogFilter` keeps only an atom reason in a crash line.
  """

  @type reasons :: %{timeout: atom(), noproc: atom(), down: atom()}

  @spec call(GenServer.server(), term(), reasons()) :: term()
  def call(server, request, reasons) do
    GenServer.call(server, request)
  catch
    # A stop reason of the server is in a tuple of its own, so it is `down`.
    :exit, {:timeout, {GenServer, :call, _}} -> exit(reasons.timeout)
    :exit, {:noproc, {GenServer, :call, _}} -> exit(reasons.noproc)
    :exit, _ -> exit(reasons.down)
  end
end
