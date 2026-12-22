defmodule MqttLensWeb.TopicsLiveLogoutTest do
  @moduledoc """
  The logout form of `MqttLensWeb.TopicsLive` (ml-afc.9, criterion 7).

  Specs: features/oidc-login.md ("Login flow" step 3: "a form with the CSRF
  token"), features/routes.md (`/auth/logout` is DELETE with the CSRF token),
  features/web-security.md (T9).

  The form is a normal HTML form (`method="post"` and `_method=delete`), not a
  LiveView event: only an HTTP response can clear the session cookie. The test
  sends the form as a browser does, with the CSRF check on.

  Not async: the tests replace the registered process
  `MqttLens.Auth.Sessions` and change the app env key `:oidc`.
  """
  use MqttLensWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MqttLens.Auth.Sessions
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir

  setup ctx do
    old = Application.fetch_env(:mqtt_lens, :oidc)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:mqtt_lens, :oidc, value)
        :error -> Application.delete_env(:mqtt_lens, :oidc)
      end
    end)

    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, "test-client-secret\n")

    # Local logout: these tests need no provider.
    table = %{
      "issuer" => "https://idp.test",
      "client_id" => "mqtt-lens",
      "client_secret_file" => secret_file,
      "logout" => "local"
    }

    url = [scheme: "https", host: "mqtt-lens.example.org", port: 443]
    Application.put_env(:mqtt_lens, :oidc, OidcConfig.load!(%{"oidc" => table}, url))

    start_test_sessions()
    token = create_session!()
    page = token |> logged_in_conn() |> get("/")
    assert html_response(page, 200)

    %{token: token, page: page}
  end

  # The one logout form of the page. Returns its hidden fields.
  defp logout_fields(html) do
    form = html |> LazyHTML.from_document() |> LazyHTML.query("form[action='/auth/logout']")

    assert Enum.count(form) == 1, "expected one form with action /auth/logout in: #{html}"
    assert form |> LazyHTML.attribute("method") |> Enum.map(&String.downcase/1) == ["post"]

    # A LiveView event handler would stop the HTTP request of the form.
    assert LazyHTML.attribute(form, "phx-submit") == []

    button = LazyHTML.query(form, "button, input[type=submit]")
    assert Enum.count(button) == 1

    label = LazyHTML.text(button) <> Enum.join(LazyHTML.attribute(button, "value"))
    assert label =~ ~r/log ?out/i

    for input <- LazyHTML.query(form, "input[name]"), into: %{} do
      [name] = LazyHTML.attribute(input, "name")
      {name, input |> LazyHTML.attribute("value") |> List.first()}
    end
  end

  defp submit(page, fields) do
    page
    |> recycle()
    |> put_private(:plug_skip_csrf_protection, false)
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post("/auth/logout", URI.encode_query(fields))
  end

  defp assert_logs_out(ctx, fields) do
    assert fields["_method"] == "delete"
    assert fields["_csrf_token"] not in [nil, ""]

    conn = submit(ctx.page, fields)

    assert conn.status == 303
    assert get_resp_header(conn, "location") == ["/auth/logged-out"]
    assert {:error, _} = Sessions.lookup(ctx.token)
  end

  test "the static page has a logout form that logs out", ctx do
    fields = ctx.page |> html_response(200) |> logout_fields()
    assert_logs_out(ctx, fields)
  end

  test "the connected LiveView has a logout form that logs out and closes it", ctx do
    {:ok, view, _html} = live(ctx.page)
    ref = Process.monitor(view.pid)

    fields = view |> render() |> logout_fields()
    assert_logs_out(ctx, fields)

    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000
  end

  test "the form has only the method and the CSRF token, no session data", ctx do
    fields = ctx.page |> html_response(200) |> logout_fields()

    assert Enum.sort(Map.keys(fields)) == ["_csrf_token", "_method"]
    refute ctx.page.resp_body =~ session_attrs().id_token
    refute ctx.page.resp_body =~ ctx.token
  end
end
