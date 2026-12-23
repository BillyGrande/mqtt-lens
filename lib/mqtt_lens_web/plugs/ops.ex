defmodule MqttLensWeb.Plugs.Ops do
  @moduledoc """
  Routes of the ops endpoint (port 9090): /healthz, /readyz and /metrics
  (Prometheus text format). Everything else is 404. No HTML is sent.
  """
  use Plug.Router

  alias MqttLens.Auth.Oidc
  alias MqttLensWeb.Telemetry.Exporter

  plug :match
  plug :dispatch

  get "/healthz" do
    send_text(conn, "ok\n")
  end

  # 503 until the OIDC discovery document passed the checks (D3, ml-afc.4).
  get "/readyz" do
    if Oidc.ready?(),
      do: send_text(conn, "ok\n"),
      else: send_text(conn, "not ready\n", 503)
  end

  get "/metrics" do
    conn
    |> put_resp_content_type("text/plain; version=0.0.4")
    |> send_resp(200, Exporter.render())
  end

  match _ do
    send_text(conn, "not found\n", 404)
  end

  defp send_text(conn, body, status \\ 200) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, body)
  end
end
