defmodule MqttLensWeb.RequestId do
  @moduledoc """
  `Plug.RequestId` that uses a request ID of the client only when it has only
  safe characters (features/web-security.md, "Errors").

  The request ID goes into the log lines. The app keeps the header
  `x-request-id` when there is exactly one value of 20 to 200 characters from
  A-Z, a-z, 0-9, `-` and `_`, so that a reverse proxy can connect its log with
  the log of the app. Otherwise it removes the header, and `Plug.RequestId`
  makes a new ID.
  """
  @behaviour Plug

  @header "x-request-id"
  @safe ~r/\A[A-Za-z0-9_-]{20,200}\z/

  @impl true
  def init(opts), do: Plug.RequestId.init(opts)

  @impl true
  def call(conn, opts), do: conn |> keep_safe_id() |> Plug.RequestId.call(opts)

  defp keep_safe_id(conn) do
    case Plug.Conn.get_req_header(conn, @header) do
      [value] -> if value =~ @safe, do: conn, else: drop(conn)
      _none_or_many -> drop(conn)
    end
  end

  # Plug.Conn.delete_req_header/2 removes only the first header of the name.
  defp drop(conn) do
    %{conn | req_headers: Enum.reject(conn.req_headers, &match?({@header, _}, &1))}
  end
end
