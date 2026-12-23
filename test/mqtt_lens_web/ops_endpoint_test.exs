defmodule MqttLensWeb.OpsEndpointTest do
  @moduledoc """
  The ops endpoint (ml-1a7.2, criterion 3): /healthz and /readyz on :9090
  return 200 and are not routed on the main endpoint (:4000).

  /readyz depends on the OIDC provider worker (ml-afc.4, criterion 8, D3):
  503 until a discovery document passed all checks, then 200.

  Specs: architecture/overview.md#architecture, architecture/observability.md,
  features/routes.md, features/web-security.md (OpsEndpoint sends no HTML),
  features/oidc-login.md "Discovery at startup".

  /metrics has the Prometheus text format (ml-y05.35.3.2). The content is in
  `MqttLensWeb.MetricsTest`.

  Not async: the /readyz tests start the provider worker under its global
  default name `MqttLens.Auth.Oidc`.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Phoenix.ConnTest

  @endpoint MqttLensWeb.OpsEndpoint

  @ops_paths ~w(/healthz /readyz /metrics)
  @always_ok_paths ~w(/healthz /metrics)

  describe "MqttLensWeb.OpsEndpoint" do
    test "is started by the application" do
      pid = Process.whereis(MqttLensWeb.OpsEndpoint)

      assert is_pid(pid) and Process.alive?(pid)
    end

    test "listens on port 9090" do
      config = Application.get_env(:mqtt_lens, MqttLensWeb.OpsEndpoint, [])

      assert get_in(config, [:http, :port]) == 9090
    end

    for path <- @always_ok_paths do
      @path path

      test "GET #{path} returns 200 and no HTML" do
        conn = get(build_conn(), @path)

        assert conn.status == 200

        for content_type <- get_resp_header(conn, "content-type") do
          refute content_type =~ "text/html"
        end
      end
    end

    test "GET /metrics returns the Prometheus text format" do
      conn = get(build_conn(), "/metrics")

      assert conn.status == 200
      assert [content_type] = get_resp_header(conn, "content-type")
      assert String.starts_with?(content_type, "text/plain; version=0.0.4")
      assert conn.resp_body =~ ~r/^# HELP mqtt_lens_/m
      assert conn.resp_body =~ ~r/^# TYPE mqtt_lens_/m
    end

    test "does not serve the main router" do
      assert status_of(fn -> get(build_conn(), "/") end) == 404
    end

    test "does not serve static files" do
      assert status_of(fn -> get(build_conn(), "/robots.txt") end) == 404
    end

    test "returns 404 for an unknown path" do
      assert status_of(fn -> get(build_conn(), "/no-such-path") end) == 404
    end
  end

  describe "/readyz and the OIDC provider worker (ml-afc.4, D3)" do
    alias MqttLens.Auth.FakeProvider
    alias MqttLens.Auth.Oidc

    test "returns 503 and no HTML when no provider worker runs" do
      assert Process.whereis(Oidc) == nil

      conn = get(build_conn(), "/readyz")

      assert conn.status == 503
      refute_html(conn)
    end

    test "returns 503 while discovery cannot be read" do
      fp = FakeProvider.start!(available: false)

      ExUnit.CaptureLog.capture_log(fn ->
        start_supervised!(
          {Oidc, issuer: fp.issuer, insecure_http_issuer: true, backoff: {10, 50}}
        )

        wait_until(fn -> FakeProvider.hits(fp, :discovery) >= 2 end)

        conn = get(build_conn(), "/readyz")

        assert conn.status == 503
        refute_html(conn)
      end)
    end

    test "returns 200 and no HTML after discovery passed the checks" do
      fp = FakeProvider.start!(available: false)

      ExUnit.CaptureLog.capture_log(fn ->
        start_supervised!(
          {Oidc, issuer: fp.issuer, insecure_http_issuer: true, backoff: {10, 50}}
        )

        wait_until(fn -> FakeProvider.hits(fp, :discovery) >= 1 end)
        assert get(build_conn(), "/readyz").status == 503

        FakeProvider.set_available(fp, true)
        wait_until(fn -> Oidc.ready?(Oidc) end)

        conn = get(build_conn(), "/readyz")

        assert conn.status == 200
        refute_html(conn)
      end)
    end

    test "/healthz stays 200 when the provider worker is not ready" do
      assert get(build_conn(), "/healthz").status == 200
    end
  end

  describe "MqttLensWeb.Endpoint (:4000)" do
    for path <- @ops_paths do
      @path path

      test "does not route #{path}" do
        assert status_of(fn ->
                 dispatch(build_conn(), MqttLensWeb.Endpoint, :get, @path, nil)
               end) == 404
      end
    end
  end

  defp refute_html(conn) do
    for content_type <- get_resp_header(conn, "content-type") do
      refute content_type =~ "text/html"
    end
  end

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  # The status of a sent response, or the Plug status of the exception that
  # the endpoint raised after it sent the error page.
  defp status_of(fun) do
    fun.().status
  rescue
    exception -> Plug.Exception.status(exception)
  end
end
