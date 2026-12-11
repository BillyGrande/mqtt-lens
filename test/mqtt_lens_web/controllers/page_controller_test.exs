defmodule MqttLensWeb.PageControllerTest do
  @moduledoc """
  The "/" page and the login page (ml-afc.6).

  This file replaces the phx.new test of the generated home page. The
  generated PageController home page goes away: "/" is now the TopicsLive
  stub (features/routes.md).

  Specs: features/routes.md (route table, "Login page", owner decision D5),
  features/web-security.md (no inline script or style).

  Contract under test:

    * GET "/" without a session redirects to "/login".
    * GET "/" with a valid session shows "Signed in as <name>", HEEx escaped.
    * GET "/login" shows a static page with the app name and one "Log in"
      submit button in a form with method="get" and action="/auth/login".
      It needs no session and shows no user data.

  Not async: the tests replace the registered process
  `MqttLens.Auth.Sessions` with one that has an injected clock.
  """
  use MqttLensWeb.ConnCase, async: false

  setup do
    start_test_sessions()
    :ok
  end

  describe "GET /" do
    test "without a session redirects to /login", %{conn: conn} do
      conn = get(conn, ~p"/")
      assert redirected_to(conn) == "/login"
    end

    test "with a valid session shows Signed in as <name>" do
      conn = create_session!() |> logged_in_conn() |> get(~p"/")
      assert html_response(conn, 200) =~ "Signed in as Alice"
    end

    test "escapes the name" do
      token = create_session!(%{name: "<script>alert(1)</script>"})
      html = token |> logged_in_conn() |> get(~p"/") |> html_response(200)

      refute html =~ "<script>alert(1)</script>"
      assert html =~ "Signed in as &lt;script&gt;alert(1)&lt;/script&gt;"
    end

    test "does not show the phx.new home page" do
      conn = create_session!() |> logged_in_conn() |> get(~p"/")
      refute html_response(conn, 200) =~ "Peace of mind from prototype to production"
    end
  end

  describe "GET /login" do
    test "shows the app name and one Log in button that starts the OIDC flow", %{conn: conn} do
      html = conn |> get("/login") |> html_response(200)
      doc = LazyHTML.from_document(html)

      assert html =~ "mqtt-lens"
      form = LazyHTML.query(doc, "form[action=\"/auth/login\"]")
      assert Enum.count(form) == 1
      assert form |> LazyHTML.attribute("method") |> Enum.map(&String.downcase/1) == ["get"]

      buttons = LazyHTML.query(form, "button, input[type=submit]")
      assert Enum.count(buttons) == 1

      assert LazyHTML.text(buttons) =~ "Log in" or
               LazyHTML.attribute(buttons, "value") == ["Log in"]

      # One Log in button on the page.
      assert doc |> LazyHTML.query("button, input[type=submit]") |> Enum.count() == 1
    end

    test "has no inline script and no inline style", %{conn: conn} do
      html = conn |> get("/login") |> html_response(200)
      doc = LazyHTML.from_document(html)

      for script <- LazyHTML.query(doc, "script") do
        assert LazyHTML.attribute(script, "src") != [],
               "inline script: #{LazyHTML.to_html(script)}"
      end

      assert Enum.count(LazyHTML.query(doc, "style")) == 0
      assert Enum.count(LazyHTML.query(doc, "[style]")) == 0
    end

    test "shows no user data, also with a valid session" do
      html = create_session!() |> logged_in_conn() |> get("/login") |> html_response(200)

      refute html =~ "Alice"
      refute html =~ "alice@example.org"
    end

    test "does not use query parameters", %{conn: conn} do
      html = conn |> get("/login?name=%3Cb%3Einjected%3C%2Fb%3E") |> html_response(200)
      refute html =~ "injected"
    end

    test "is GET only", %{conn: conn} do
      status =
        try do
          post(conn, "/login").status
        rescue
          error -> Plug.Exception.status(error)
        end

      assert status == 404
    end
  end
end
