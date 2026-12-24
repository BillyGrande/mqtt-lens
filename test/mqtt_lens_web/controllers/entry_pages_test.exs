defmodule MqttLensWeb.EntryPagesTest do
  @moduledoc """
  The design of the pages before the login: `/login`, `/auth/logged-out` and
  the 403 page of the login (ml-40j.15, criteria 1 to 4 and 7).

  The contract for the markup:

    * One `main.entry-page` with `.entry-content` (the text and the action)
      and `svg.entry-art` (the drawing, `aria-hidden="true"`).
    * One `h1` with the text "mqtt-lens".
    * Exactly one main action, with the class `entry-button`.

  The tests do not check the full HTML, the colors or the coordinates.
  Criteria 5 and 6 need a browser and are not in this file.

  Not async: the tests change app env keys, replace `Auth.Sessions` and start
  the provider worker under its default name.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLens.Auth.FakeProvider
  alias MqttLens.Auth.Oidc
  alias MqttLens.Authz.Role
  alias MqttLens.Config.Oidc, as: OidcConfig

  @moduletag :tmp_dir
  @moduletag :capture_log

  @pages [:login, :logged_out, :forbidden]

  # The frozen MqttLensWeb.AuthControllerTest and AuthLogoutTest use the same
  # texts: the two sentences of the logged-out page stay together.
  @logged_out_text "Your mqtt-lens session has ended. " <>
                     "Your session at the identity provider can still be active."
  @forbidden_text "Access denied. Your account has no role in mqtt-lens."

  setup do
    start_test_sessions()
    :ok
  end

  # -- criterion 1: one layout ------------------------------------------------

  for page <- @pages do
    describe "the #{page} page (criterion 1)" do
      test "has one h1 mqtt-lens in the one main.entry-page", ctx do
        doc = document(unquote(page), ctx)

        assert count(doc, "main") == 1
        assert count(doc, "main.entry-page") == 1
        assert count(doc, "h1") == 1
        assert count(doc, "main.entry-page h1") == 1
        assert text(doc, "h1") == "mqtt-lens"
      end

      test "has one .entry-content with a text and the one main action", ctx do
        doc = document(unquote(page), ctx)

        assert count(doc, "main.entry-page .entry-content") == 1
        assert count(doc, ".entry-button") == 1
        assert count(doc, ".entry-content .entry-button") == 1

        paragraphs =
          doc
          |> LazyHTML.query(".entry-content p")
          |> Enum.map(&normalize(LazyHTML.text(&1)))

        assert Enum.any?(paragraphs, &(String.length(&1) > 10)),
               "no text in .entry-content: #{inspect(paragraphs)}"
      end

      test "has the drawing beside the content, not in it", ctx do
        doc = document(unquote(page), ctx)

        assert count(doc, "svg") == 1
        assert count(doc, "main.entry-page svg.entry-art") == 1
        assert count(doc, ".entry-content svg.entry-art") == 0
      end
    end
  end

  # -- criterion 2: the drawing and no foreign or inline content --------------

  for page <- @pages do
    describe "the drawing and the files of the #{page} page (criterion 2)" do
      test "the drawing is hidden from a screen reader", ctx do
        doc = document(unquote(page), ctx)
        art = LazyHTML.query(doc, "svg.entry-art")

        assert LazyHTML.attribute(art, "aria-hidden") == ["true"]
        assert count(doc, "svg.entry-art title") == 0
        assert count(doc, "svg.entry-art desc") == 0
        assert count(doc, "svg.entry-art a") == 0
        assert count(doc, "svg.entry-art [tabindex]") == 0
      end

      test "the drawing shows example topics with no real address", ctx do
        drawing = text(document(unquote(page), ctx), "svg.entry-art")

        assert drawing =~ ~r"[a-z0-9-]+/[a-z0-9-]+", "no topic in the drawing"
        refute drawing =~ "://"
        refute drawing =~ "@"
        refute drawing =~ ~r"\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}"
        refute drawing =~ ~r"[a-z]\.[a-z]{2,}", "the drawing has a host name"
      end

      test "has no inline style and no inline script", ctx do
        doc = document(unquote(page), ctx)

        assert count(doc, "style") == 0
        assert count(doc, "[style]") == 0
        assert count(doc, "svg script") == 0

        for script <- LazyHTML.query(doc, "script") do
          assert LazyHTML.attribute(script, "src") != [],
                 "inline script: #{LazyHTML.to_html(script)}"
        end

        for {name, value} <- attributes(doc) do
          refute String.starts_with?(name, "on"), "event handler #{name}=#{inspect(value)}"
        end
      end

      test "loads and links no address of another host", ctx do
        doc = document(unquote(page), ctx)

        addresses =
          for {name, value} <- attributes(doc),
              name in ~w(src srcset href xlink:href action formaction data poster),
              do: {name, value}

        urls =
          for {name, value} <- attributes(doc),
              [_, target] <- Regex.scan(~r/url\(\s*['"]?([^'")]*)/i, value),
              do: {name, target}

        # The stylesheet of the app, at the least.
        assert addresses != []

        for {name, value} <- addresses ++ urls do
          assert value =~ ~r"\A(#|/(?![/\\]))",
                 "#{name}=#{inspect(value)} is not an address of this host"
        end
      end
    end
  end

  describe "the drawing is the same for each request (criterion 2)" do
    test "the three pages have the same drawing", ctx do
      [login, logged_out, forbidden] = for page <- @pages, do: drawing(document(page, ctx))

      assert login == logged_out
      assert login == forbidden
    end

    test "the content of /login has no value of the session or the request" do
      plain = build_conn() |> get("/login") |> html_response(200) |> LazyHTML.from_document()

      full =
        create_session!()
        |> logged_in_conn()
        |> put_req_cookie("extra", "injected-cookie")
        |> put_req_header("accept-language", "el")
        |> put_req_header("user-agent", "injected-agent")
        |> get("/login?name=injected&topic=injected%2Ftopic")
        |> html_response(200)
        |> LazyHTML.from_document()

      assert count(plain, "main.entry-page") == 1
      assert main(full) == main(plain)
    end
  end

  test "the stylesheet loads no file from another host (criterion 2)" do
    css = File.read!(Path.expand("../../../assets/css/app.css", __DIR__))

    refute css =~ ~r/url\(\s*['"]?\s*([a-z][a-z0-9+.-]*:)?\/\//i
    refute css =~ ~r/@import\s+(url\()?\s*['"]?\s*([a-z][a-z0-9+.-]*:)?\/\//i
  end

  # -- criterion 3: the actions -----------------------------------------------

  describe "the actions keep their targets and texts (criterion 3)" do
    test "/login has a GET form to /auth/login with the button Log in", ctx do
      doc = document(:login, ctx)
      form = LazyHTML.query(doc, ".entry-content form")

      assert LazyHTML.attribute(form, "action") == ["/auth/login"]
      assert form |> LazyHTML.attribute("method") |> Enum.map(&String.downcase/1) == ["get"]
      assert count(doc, ".entry-content form button.entry-button") == 1
      assert count(doc, ".entry-content form button.entry-button[type=button]") == 0
      assert text(doc, ".entry-button") == "Log in"
    end

    test "/auth/logged-out has the link Log in again to /auth/login", ctx do
      doc = document(:logged_out, ctx)

      assert count(doc, ".entry-content a.entry-button[href='/auth/login']") == 1
      assert text(doc, ".entry-button") == "Log in again"
      assert text(doc, ".entry-content") =~ @logged_out_text
    end

    test "the 403 page has the link Back to the login page to /login", ctx do
      doc = document(:forbidden, ctx)

      assert count(doc, ".entry-content a.entry-button[href='/login']") == 1
      assert text(doc, ".entry-button") == "Back to the login page"
      assert text(doc, ".entry-content") =~ @forbidden_text
    end
  end

  # -- criterion 4: the title -------------------------------------------------

  describe "the title of the browser tab is mqtt-lens (criterion 4)" do
    for page <- @pages do
      test "on the #{page} page", ctx do
        assert_title(document(unquote(page), ctx))
      end
    end

    test "on the topics page with a session" do
      create_session!()
      |> logged_in_conn()
      |> get(~p"/")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> assert_title()
    end
  end

  # -- criterion 7: static pages stay static ----------------------------------

  describe "GET /auth/logged-out stays the same for each request (criterion 7)" do
    test "two requests give the same bytes and no cookie" do
      first = get(build_conn(), "/auth/logged-out")

      second =
        create_session!()
        |> logged_in_conn()
        |> put_req_header("accept-language", "el")
        |> get("/auth/logged-out?name=injected")

      assert html_response(first, 200) == html_response(second, 200)
      assert get_resp_header(first, "set-cookie") == []
      assert get_resp_header(second, "set-cookie") == []
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp document(:login, _ctx), do: page_document(get(build_conn(), "/login"), 200)

  defp document(:logged_out, _ctx),
    do: page_document(get(build_conn(), "/auth/logged-out"), 200)

  defp document(:forbidden, ctx), do: page_document(forbidden_conn(ctx), 403)

  defp page_document(conn, status),
    do: conn |> html_response(status) |> LazyHTML.from_document()

  # A full login of a user whose groups give no role.
  defp forbidden_conn(ctx) do
    keep_env([:oidc, :roles])
    fp = FakeProvider.start!()
    Application.put_env(:mqtt_lens, :oidc, oidc_config(ctx, fp))
    Application.put_env(:mqtt_lens, :roles, roles())
    start_supervised!({Oidc, issuer: fp.issuer, insecure_http_issuer: true})
    wait_until_ready(500)

    FakeProvider.put_id_token_claims(fp, &Map.put(&1, "groups", ["/not-a-role-group"]))

    login = get(build_conn(), "/auth/login")
    [location] = get_resp_header(login, "location")
    params = location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    code = FakeProvider.authorize(fp, params)

    build_conn()
    |> put_req_cookie("__Host-mlens-flow", login.resp_cookies["__Host-mlens-flow"].value)
    |> get("/auth/callback", %{"code" => code, "state" => params["state"]})
  end

  defp oidc_config(ctx, fp) do
    secret_file = Path.join(ctx.tmp_dir, "client_secret")
    File.write!(secret_file, fp.client_secret <> "\n")

    table = %{
      "issuer" => fp.issuer,
      "insecure_http_issuer" => true,
      "client_id" => fp.client_id,
      "client_secret_file" => secret_file,
      "scopes" => ["openid", "groups"]
    }

    OidcConfig.load!(%{"oidc" => table},
      scheme: "https",
      host: "mqtt-lens.example.org",
      port: 443
    )
  end

  defp roles do
    {:ok, viewer} =
      Role.new(%{
        "name" => "viewer",
        "groups" => ["/mqtt-lens/dev"],
        "allow" => ["plant/#"],
        "deny" => []
      })

    [viewer]
  end

  defp keep_env(keys) do
    old = for key <- keys, do: {key, Application.fetch_env(:mqtt_lens, key)}

    on_exit(fn ->
      Enum.each(old, fn
        {key, {:ok, value}} -> Application.put_env(:mqtt_lens, key, value)
        {key, :error} -> Application.delete_env(:mqtt_lens, key)
      end)
    end)
  end

  defp wait_until_ready(0), do: flunk("the provider worker is not ready")

  defp wait_until_ready(tries) do
    unless Oidc.ready?() do
      Process.sleep(10)
      wait_until_ready(tries - 1)
    end
  end

  defp assert_title(doc) do
    assert count(doc, "head title") == 1
    assert text(doc, "head title") == "mqtt-lens"
    refute LazyHTML.to_html(doc) =~ "Phoenix Framework"
  end

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  defp text(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> normalize()

  defp normalize(text), do: text |> String.split() |> Enum.join(" ")

  defp main(doc), do: doc |> LazyHTML.query("main.entry-page") |> LazyHTML.to_html()

  defp drawing(doc) do
    html = doc |> LazyHTML.query("svg.entry-art") |> LazyHTML.to_html()
    assert html != "", "no drawing"
    html
  end

  # All {name, value} attribute pairs of all elements of the document.
  defp attributes(doc), do: doc |> LazyHTML.to_tree() |> tree_attributes()

  defp tree_attributes(nodes) do
    Enum.flat_map(nodes, fn
      {_tag, attrs, children} -> attrs ++ tree_attributes(children)
      _text_or_comment -> []
    end)
  end
end
