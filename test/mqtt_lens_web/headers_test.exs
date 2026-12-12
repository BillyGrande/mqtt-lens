defmodule MqttLensWeb.HeadersTest do
  @moduledoc """
  Web-security response headers on every response type of the main endpoint
  (ml-1a7.2, criterion 1), the request body limit and no multipart
  (ml-1a7.1.7), and the encrypted session cookie (ml-1a7.1.8).

  Specs: features/web-security.md (Response headers, Request limits),
  features/sessions.md.
  """
  use MqttLensWeb.ConnCase, async: true

  @fixed_headers %{
    "strict-transport-security" => "max-age=63072000; includeSubDomains",
    "x-content-type-options" => "nosniff",
    "referrer-policy" => "no-referrer",
    "cross-origin-opener-policy" => "same-origin",
    "cross-origin-resource-policy" => "same-origin",
    "permissions-policy" => "camera=(), microphone=(), geolocation=()"
  }

  @body_limit 16 * 1024

  defp header_values(headers, name) do
    for {key, value} <- headers, String.downcase(key) == name, do: value
  end

  defp assert_security_headers(headers) do
    for {name, expected} <- @fixed_headers do
      assert header_values(headers, name) == [expected],
             "expected exactly one #{name}: #{expected}, got #{inspect(header_values(headers, name))}"
    end

    assert [csp] = header_values(headers, "content-security-policy"),
           "expected exactly one content-security-policy header"

    assert_csp(csp)

    assert header_values(headers, "access-control-allow-origin") == [],
           "no CORS headers are allowed"
  end

  defp assert_csp(csp) do
    directives =
      csp
      |> String.split(";")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(fn directive ->
        [name | sources] = String.split(directive, ~r/\s+/)
        {name, sources}
      end)

    names = Enum.map(directives, &elem(&1, 0))
    assert names == Enum.uniq(names), "duplicate CSP directive in: #{csp}"

    directives = Map.new(directives)
    host = MqttLensWeb.Endpoint.host()

    expected = %{
      "default-src" => ["'none'"],
      "script-src" => ["'self'"],
      "style-src" => ["'self'"],
      "img-src" => ["'self'", "data:"],
      "connect-src" => ["'self'", "wss://" <> host],
      "font-src" => ["'self'"],
      "base-uri" => ["'none'"],
      "frame-ancestors" => ["'none'"]
    }

    assert Enum.sort(Map.keys(directives)) ==
             Enum.sort(["form-action" | Map.keys(expected)]),
           "CSP directives differ from web-security.md: #{csp}"

    for {name, sources} <- expected do
      assert directives[name] == sources,
             "CSP #{name}: expected #{inspect(sources)}, got #{inspect(directives[name])}"
    end

    assert ["'self'", keycloak] = directives["form-action"],
           "CSP form-action must be 'self' plus one https Keycloak origin: #{csp}"

    assert keycloak =~ ~r{\Ahttps://[A-Za-z0-9.-]+(:\d+)?\z},
           "CSP form-action Keycloak origin must be an exact https origin: #{keycloak}"
  end

  defp html_conn(conn), do: put_req_header(conn, "accept", "text/html")

  describe "HTML response" do
    test "GET /login has every security header and Cache-Control: no-store", %{conn: conn} do
      conn = conn |> html_conn() |> get(~p"/login")

      assert html_response(conn, 200)
      assert_security_headers(conn.resp_headers)
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end
  end

  describe "static asset response" do
    test "a digested (vsn) asset has every security header and is immutable", %{conn: conn} do
      conn = get(conn, "/images/logo.svg?vsn=d")

      assert conn.status == 200
      assert_security_headers(conn.resp_headers)

      assert get_resp_header(conn, "cache-control") == [
               "public, max-age=31536000, immutable"
             ]
    end

    test "a non-digested asset has every security header and is not immutable", %{conn: conn} do
      conn = get(conn, "/robots.txt")

      assert conn.status == 200
      assert_security_headers(conn.resp_headers)

      for value <- get_resp_header(conn, "cache-control") do
        refute value =~ "immutable"
      end
    end
  end

  describe "404 response" do
    test "an unknown path has every security header and Cache-Control: no-store",
         %{conn: conn} do
      assert {404, headers} = sent_response(fn -> conn |> html_conn() |> get("/no-such-page") end)

      assert_security_headers(headers)
      assert header_values(headers, "cache-control") == ["no-store"]
    end

    test "a missing file under a static path has every security header", %{conn: conn} do
      assert {404, headers} =
               sent_response(fn -> conn |> html_conn() |> get("/images/missing.svg") end)

      assert_security_headers(headers)
      assert header_values(headers, "cache-control") == ["no-store"]
    end
  end

  describe "error responses" do
    test "400 (query string that is not UTF-8) has every security header", %{conn: conn} do
      assert {400, headers} = sent_response(fn -> conn |> html_conn() |> get("/?a=%FF") end)

      assert_security_headers(headers)
      assert header_values(headers, "cache-control") == ["no-store"]
    end

    test "413 (body too large) has every security header", %{conn: conn} do
      assert {413, headers} = sent_response(fn -> post_form(conn, @body_limit + 1) end)

      assert_security_headers(headers)
      assert header_values(headers, "cache-control") == ["no-store"]
    end

    test "415 (multipart body) has every security header", %{conn: conn} do
      assert {415, headers} = sent_response(fn -> post_multipart(conn) end)

      assert_security_headers(headers)
      assert header_values(headers, "cache-control") == ["no-store"]
    end
  end

  describe "request body limit (16 KiB)" do
    test "a urlencoded body of exactly 16 KiB passes the parser", %{conn: conn} do
      # No POST route exists, so a body that passes Plug.Parsers ends in a 404.
      assert {404, _headers} = sent_response(fn -> post_form(conn, @body_limit) end)
    end

    test "a urlencoded body of 16 KiB + 1 byte is refused with 413", %{conn: conn} do
      assert {413, _headers} = sent_response(fn -> post_form(conn, @body_limit + 1) end)
    end

    test "a multipart body is refused with 415 (no uploads)", %{conn: conn} do
      assert {415, _headers} = sent_response(fn -> post_multipart(conn) end)
    end
  end

  describe "session cookie" do
    test "the session cookie is encrypted, not only signed", %{conn: conn} do
      conn = conn |> html_conn() |> get(~p"/login")

      assert html_response(conn, 200)
      assert map_size(conn.resp_cookies) > 0, "GET /login must set the session cookie"

      for {name, %{value: value}} <- conn.resp_cookies do
        plain_parts =
          value
          |> String.split(".")
          |> Enum.flat_map(fn part ->
            case Base.url_decode64(part, padding: false) do
              {:ok, decoded} -> [decoded]
              :error -> []
            end
          end)

        refute Enum.any?(plain_parts, &String.contains?(&1, "_csrf_token")),
               "cookie #{name} shows the session content in clear text"
      end
    end
  end

  # Status and headers of the response that the endpoint sent. Phoenix sends
  # a 404 for an unknown route without a raise; for other errors it sends the
  # error page and then raises again.
  defp sent_response(fun) do
    conn = fun.()
    {conn.status, conn.resp_headers}
  rescue
    exception ->
      receive do
        {ref, {status, headers, _body}} when is_reference(ref) -> {status, headers}
      after
        0 -> flunk("no response sent before: " <> Exception.message(exception))
      end
  end

  defp post_form(conn, size) do
    body = "a=" <> String.duplicate("x", size - 2)
    assert byte_size(body) == size

    conn
    |> html_conn()
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post("/", body)
  end

  defp post_multipart(conn) do
    boundary = "mqttlensboundary"

    body =
      Enum.join(
        [
          "--#{boundary}",
          ~s(Content-Disposition: form-data; name="file"; filename="a.txt"),
          "Content-Type: text/plain",
          "",
          "hello",
          "--#{boundary}--",
          ""
        ],
        "\r\n"
      )

    conn
    |> html_conn()
    |> put_req_header("content-type", "multipart/form-data; boundary=#{boundary}")
    |> post("/", body)
  end
end

defmodule MqttLensWeb.HeadersInsecureIssuerTest do
  @moduledoc """
  CSP form-action with the `insecure_http_issuer` key (ml-afc.1, criterion 6).

  Specs: features/web-security.md (`<issuer-origin>`), features/oidc-login.md
  "Test and development exception: http issuer".

  The tests build the config with `MqttLens.Config.load!/2` and put the
  checked values into the app env as prod `config/runtime.exs` does
  (`:oidc_origin` and `:oidc_insecure_http_issuer`). Not async: the tests
  change the app env, so no async test runs at the same time.
  """
  use MqttLensWeb.ConnCase, async: false

  @moduletag :tmp_dir

  alias MqttLens.Config

  setup do
    saved =
      for key <- [:oidc_origin, :oidc_insecure_http_issuer], into: %{} do
        {key, Application.fetch_env(:mqtt_lens, key)}
      end

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:mqtt_lens, key, value)
        {key, :error} -> Application.delete_env(:mqtt_lens, key)
      end)
    end)

    :ok
  end

  defp write_secrets(dir) do
    File.write!(Path.join(dir, "secret_key_base"), String.duplicate("k", 64) <> "-headers")
    File.write!(Path.join(dir, "signing_salt"), "signing-salt-headers")
    File.write!(Path.join(dir, "encryption_salt"), "encryption-salt-headers")
    dir
  end

  defp load(oidc, dir) do
    Config.load!(
      %{
        "public_host" => "lens.example.org",
        "check_origin" => ["https://lens.example.org"],
        "oidc" => oidc
      },
      write_secrets(dir)
    )
  end

  # Puts the checked config into the app env, as prod runtime.exs does.
  defp apply_config(config) do
    Application.put_env(:mqtt_lens, :oidc_origin, config.issuer_origin)
    Application.put_env(:mqtt_lens, :oidc_insecure_http_issuer, config.insecure_http_issuer)
  end

  defp form_action(conn) do
    conn = conn |> put_req_header("accept", "text/html") |> get(~p"/login")
    assert html_response(conn, 200)
    assert [csp] = get_resp_header(conn, "content-security-policy")

    csp
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.find_value(fn directive ->
      case String.split(directive, ~r/\s+/) do
        ["form-action" | sources] -> sources
        _ -> nil
      end
    end)
  end

  test "the key true and an http issuer: form-action has the http origin with its port",
       %{conn: conn, tmp_dir: dir} do
    %{"issuer" => "http://localhost:8080/realms/example", "insecure_http_issuer" => true}
    |> load(dir)
    |> apply_config()

    assert form_action(conn) == ["'self'", "http://localhost:8080"]
  end

  test "the key true and an http issuer on port 80: form-action has the origin with no port",
       %{conn: conn, tmp_dir: dir} do
    %{"issuer" => "http://idp.test:80/realms/example", "insecure_http_issuer" => true}
    |> load(dir)
    |> apply_config()

    assert form_action(conn) == ["'self'", "http://idp.test"]
  end

  test "the key false: form-action has no http:// origin", %{conn: conn, tmp_dir: dir} do
    %{"issuer" => "https://kc.example:8443/realms/example", "insecure_http_issuer" => false}
    |> load(dir)
    |> apply_config()

    sources = form_action(conn)
    assert sources == ["'self'", "https://kc.example:8443"]
    refute Enum.any?(sources, &String.starts_with?(&1, "http://"))
  end

  test "the key absent (test config): form-action has no http:// origin", %{conn: conn} do
    sources = form_action(conn)
    assert ["'self'" | _] = sources
    refute Enum.any?(sources, &String.starts_with?(&1, "http://"))
  end

  test "the key true and an https issuer: form-action has only the https origin",
       %{conn: conn, tmp_dir: dir} do
    %{"issuer" => "https://kc.example/realms/example", "insecure_http_issuer" => true}
    |> load(dir)
    |> apply_config()

    assert form_action(conn) == ["'self'", "https://kc.example"]
  end
end

defmodule MqttLensWeb.HeadersDiscoveryOriginsTest do
  @moduledoc """
  CSP form-action from the checked discovery document (ml-afc.4,
  criterion 7).

  Specs: features/web-security.md (form-action: the issuer origin and the
  origins of `authorization_endpoint` and `end_session_endpoint`),
  features/oidc-login.md "Test and development exception: http issuer".

  The tests start the provider worker under its default name
  `MqttLens.Auth.Oidc` against `MqttLens.Auth.FakeProvider` (http, so the
  key `insecure_http_issuer` is true). Not async: the worker name and the app
  env are global.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc

  setup do
    saved =
      for key <- [:oidc_origin, :oidc_insecure_http_issuer], into: %{} do
        {key, Application.fetch_env(:mqtt_lens, key)}
      end

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:mqtt_lens, key, value)
        {key, :error} -> Application.delete_env(:mqtt_lens, key)
      end)
    end)

    :ok
  end

  defp form_action(conn) do
    conn = conn |> put_req_header("accept", "text/html") |> get(~p"/login")
    assert html_response(conn, 200)
    assert [csp] = get_resp_header(conn, "content-security-policy")

    csp
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.find_value(fn directive ->
      case String.split(directive, ~r/\s+/) do
        ["form-action" | sources] -> sources
        _ -> nil
      end
    end)
  end

  defp wait_ready do
    Enum.reduce_while(1..300, nil, fn _, _ ->
      if Oidc.ready?(Oidc) do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end) || flunk("the provider worker did not become ready")
  end

  defp start_provider_and_worker(discovery_fun) do
    fp = FakeProvider.start!()
    FakeProvider.put_discovery(fp, discovery_fun)

    # As prod config/runtime.exs does for this issuer.
    Application.put_env(:mqtt_lens, :oidc_origin, fp.origin)
    Application.put_env(:mqtt_lens, :oidc_insecure_http_issuer, true)

    start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true, backoff: {10, 50}})

    wait_ready()
    fp
  end

  test "form-action has the issuer origin and the authorization and end-session origins",
       %{conn: conn} do
    fp =
      start_provider_and_worker(fn doc ->
        doc
        |> Map.put("authorization_endpoint", "http://localhost:18080/realms/test/auth")
        |> Map.put("end_session_endpoint", "http://127.0.0.2:18081/realms/test/logout")
      end)

    assert ["'self'" | origins] = form_action(conn)

    assert Enum.sort(origins) ==
             Enum.sort([fp.origin, "http://localhost:18080", "http://127.0.0.2:18081"])
  end

  test "token_endpoint and jwks_uri origins are not in form-action", %{conn: conn} do
    fp =
      start_provider_and_worker(fn doc ->
        Map.put(doc, "token_endpoint", "http://localhost:18082/realms/test/token")
      end)

    assert form_action(conn) == ["'self'", fp.origin]
  end

  test "same origin for all endpoints: form-action has the issuer origin one time",
       %{conn: conn} do
    fp = start_provider_and_worker(& &1)

    assert form_action(conn) == ["'self'", fp.origin]
  end

  test "after the worker stops, form-action has only 'self' and the configured issuer origin",
       %{conn: conn} do
    start_provider_and_worker(fn doc ->
      Map.put(doc, "authorization_endpoint", "http://localhost:18080/realms/test/auth")
    end)

    :ok = stop_supervised(Oidc)
    Application.put_env(:mqtt_lens, :oidc_origin, "https://keycloak.localhost")
    Application.put_env(:mqtt_lens, :oidc_insecure_http_issuer, false)

    assert form_action(conn) == ["'self'", "https://keycloak.localhost"]
  end
end
