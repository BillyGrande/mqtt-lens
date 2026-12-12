defmodule MqttLensWeb.EndpointSessionTest do
  @moduledoc """
  The session cookie of the endpoint (ml-afc.6, criteria 1 and 2; fixes
  ml-1a7.2.13).

  Specs: features/sessions.md ("Sessions"), features/web-security.md
  ("Cross-site protection (T9)").

  Contract under test:

    * The cookie is `__Host-mlens` with `Secure`, `HttpOnly`,
      `SameSite=Lax`, `Path=/` and no `Domain`. It is signed and encrypted.
    * After `MqttLensWeb.Auth.log_in/2` the cookie holds only the session
      token and `live_socket_id`. The test decodes the cookie.
    * `MqttLensWeb.Endpoint.session_options/0` raises when
      `session_signing_salt` or `session_encryption_salt` is not set (missing
      key or nil). No path gives a signed-only cookie.

  Not async: the salt tests change the endpoint config.
  """
  use MqttLensWeb.ConnCase, async: false

  alias MqttLensWeb.Auth
  alias MqttLensWeb.Endpoint
  alias Plug.Session.COOKIE

  @cookie "__Host-mlens"

  # A response with the session cookie that log_in/2 writes.
  defp login_response(token) do
    build_conn()
    |> bypass_through(MqttLensWeb.Router, [:browser])
    |> get("/")
    |> Auth.log_in(token)
    |> send_resp(200, "ok")
  end

  defp set_cookie_header(conn) do
    headers = get_resp_header(conn, "set-cookie")
    assert [header] = Enum.filter(headers, &String.starts_with?(&1, @cookie <> "="))
    header
  end

  defp cookie_opts(drop) do
    Endpoint.session_options()
    |> Keyword.drop([:store | drop])
    |> COOKIE.init()
  end

  defp decode(conn, value, drop \\ []) do
    {_sid, term} = COOKIE.get(conn, value, cookie_opts(drop))
    term
  end

  describe "session cookie (criterion 1)" do
    test "session_options name the cookie __Host-mlens with the required attributes" do
      opts = Endpoint.session_options()

      assert opts[:store] == :cookie
      assert opts[:key] == @cookie
      assert opts[:secure] == true
      assert opts[:http_only] in [true, nil]
      assert opts[:same_site] == "Lax"
      assert opts[:path] in ["/", nil]
      refute Keyword.has_key?(opts, :domain)
      assert is_binary(opts[:signing_salt]) and opts[:signing_salt] != ""
      assert is_binary(opts[:encryption_salt]) and opts[:encryption_salt] != ""
    end

    test "the set-cookie header has Secure, HttpOnly, SameSite=Lax, Path=/ and no Domain" do
      conn = login_response(create_session!())
      header = set_cookie_header(conn)
      attrs = header |> String.split(";") |> Enum.map(&String.trim/1) |> tl()
      lower = Enum.map(attrs, &String.downcase/1)

      assert "secure" in lower, header
      assert "httponly" in lower, header
      assert "samesite=lax" in lower, header
      assert "path=/" in lower, header
      refute Enum.any?(lower, &String.starts_with?(&1, "domain")), header
    end

    test "the cookie is encrypted: it decodes only with the encryption salt" do
      token = create_session!()
      conn = login_response(token)
      value = conn.resp_cookies[@cookie].value

      refute value =~ token

      refute Enum.any?(
               String.split(value, "."),
               &(Base.url_decode64(&1, padding: false) == {:ok, token})
             )

      assert %{} = session = decode(conn, value)
      assert token in Map.values(session)

      # Signed-only decoding (no encryption salt) gives nothing.
      assert decode(conn, value, [:encryption_salt]) == %{}
    end

    test "after log_in the cookie holds only the token and live_socket_id" do
      token = create_session!()
      conn = login_response(token)
      session = decode(conn, conn.resp_cookies[@cookie].value)

      assert session["live_socket_id"] == socket_id(token)
      assert [token_key] = Map.keys(session) -- ["live_socket_id"]
      assert session[token_key] == token
    end

    test "the cookie of a rendered page holds no user data" do
      token = create_session!()
      conn = token |> logged_in_conn() |> get("/")
      assert html_response(conn, 200)

      for {@cookie, %{value: value}} <- conn.resp_cookies do
        session = decode(conn, value)
        allowed = [token_key(token), "live_socket_id", "_csrf_token"]

        assert Map.keys(session) -- allowed == [], inspect(Map.keys(session))
        dump = inspect(session, limit: :infinity, printable_limit: :infinity)

        for data <- ["alice@example.org", "Alice", "user-1", "viewer", "eyJ."] do
          refute dump =~ data
        end
      end
    end
  end

  describe "salts fail closed (criterion 2, ml-1a7.2.13)" do
    setup do
      original = Application.fetch_env!(:mqtt_lens, Endpoint)
      on_exit(fn -> :ok = Endpoint.config_change([{Endpoint, original}], []) end)
      %{original: original}
    end

    defp change_config(original, fun) do
      :ok = Endpoint.config_change([{Endpoint, fun.(original)}], [])
    end

    for salt <- [:session_signing_salt, :session_encryption_salt] do
      @salt salt

      test "session_options raise when #{salt} is missing", %{original: original} do
        change_config(original, &Keyword.delete(&1, @salt))
        assert Endpoint.config(@salt) == nil

        assert_raises(fn -> Endpoint.session_options() end)
      end

      test "session_options raise when #{salt} is nil", %{original: original} do
        change_config(original, &Keyword.put(&1, @salt, nil))

        assert_raises(fn -> Endpoint.session_options() end)
      end

      test "a request gives no signed-only cookie when #{salt} is missing", %{
        original: original
      } do
        change_config(original, &Keyword.delete(&1, @salt))

        result =
          try do
            build_conn() |> get("/")
          rescue
            error -> {:raised, error}
          end

        case result do
          {:raised, error} ->
            refute is_struct(error, Phoenix.Router.NoRouteError)

          %Plug.Conn{} = conn ->
            assert conn.status >= 500
            refute Map.has_key?(conn.resp_cookies, @cookie)
        end
      end
    end
  end

  defp assert_raises(fun) do
    fun.()
  rescue
    _error -> :ok
  else
    value -> flunk("expected a raise, got #{inspect(value, limit: 3)}")
  end
end
