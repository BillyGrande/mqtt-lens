defmodule MqttLens.Integration.KeycloakClient do
  @moduledoc """
  The Keycloak side of the full login test (ml-afc.10, owner decision D8,
  architecture/testing.md "Full login test").

  It is a small browser on `:httpc` for one origin. It keeps its own cookie
  map and sends each cookie that it got, also a `Secure` cookie over
  `http://localhost` (a browser does the same, because `http://localhost` is a
  secure context). It never follows a redirect: the caller sees each one. A
  URL with an other origin raises, so no cookie goes to an other server.
  """

  @timeout_ms 20_000

  @enforce_keys [:origin]
  defstruct [:origin, cookies: %{}]

  @type t :: %__MODULE__{
          origin: String.t(),
          cookies: %{String.t() => %{value: String.t(), secure: boolean()}}
        }
  @type response :: %{
          status: pos_integer(),
          headers: [{String.t(), String.t()}],
          body: binary(),
          sent_cookies: [String.t()]
        }

  @doc "A client with no cookies for the origin of `url`."
  @spec new(String.t()) :: t()
  def new(url), do: %__MODULE__{origin: origin(url)}

  @doc "Sends a GET request."
  @spec get(t(), String.t()) :: {response(), t()}
  def get(client, url), do: request(client, :get, url, nil)

  @doc "Sends a form (`application/x-www-form-urlencoded`) with POST."
  @spec post_form(t(), String.t(), map()) :: {response(), t()}
  def post_form(client, url, fields), do: request(client, :post, url, URI.encode_query(fields))

  @doc """
  Opens the authorization URL of the app, fills in the Keycloak login form and
  sends it. Returns the response to the form: a redirect to the callback when
  the credentials are correct.
  """
  @spec log_in(t(), String.t(), String.t(), String.t()) :: {response(), t()}
  def log_in(client, authorization_url, username, password) do
    {page, client} = get(client, authorization_url)
    {action, fields} = login_form!(page)
    fields = Map.merge(fields, %{"username" => username, "password" => password})
    post_form(client, action, fields)
  end

  @doc "True when the page has the Keycloak login form."
  @spec login_form?(response()) :: boolean()
  def login_form?(page), do: page.status == 200 and Enum.count(login_form(page.body)) == 1

  @doc "The value of the one header `name` (lower case), or `nil`."
  @spec header(response(), String.t()) :: String.t() | nil
  def header(response, name) do
    Enum.find_value(response.headers, fn {key, value} -> if key == name, do: value end)
  end

  @doc """
  Puts the cookies of the `set-cookie` headers into the cookie map. An empty
  value or `Max-Age=0` deletes the cookie.
  """
  @spec put_cookies(t(), [{String.t(), String.t()}]) :: t()
  def put_cookies(client, headers) do
    cookies =
      for {"set-cookie", header} <- headers, reduce: client.cookies do
        cookies -> put_cookie(cookies, header)
      end

    %{client | cookies: cookies}
  end

  @doc "The value of the `cookie` request header: all cookies of the map."
  @spec cookie_header(t()) :: String.t()
  def cookie_header(client),
    do: Enum.map_join(client.cookies, "; ", fn {name, %{value: value}} -> "#{name}=#{value}" end)

  # -- internal ---------------------------------------------------------------

  defp request(client, method, url, body) do
    if origin(url) != client.origin,
      do: raise(ArgumentError, "the URL is not on #{client.origin}: #{origin(url)}")

    headers =
      if client.cookies == %{},
        do: [],
        else: [{~c"cookie", client |> cookie_header() |> String.to_charlist()}]

    request =
      if method == :post,
        do: {url, headers, ~c"application/x-www-form-urlencoded", body},
        else: {url, headers}

    {:ok, {{_version, status, _reason}, headers, body}} =
      :httpc.request(method, request, [autoredirect: false, timeout: @timeout_ms],
        body_format: :binary
      )

    headers = for {k, v} <- headers, do: {k |> to_string() |> String.downcase(), to_string(v)}

    response = %{
      status: status,
      headers: headers,
      body: body,
      sent_cookies: Map.keys(client.cookies)
    }

    {response, put_cookies(client, headers)}
  end

  defp origin(url) do
    uri = URI.parse(url)
    "#{uri.scheme}://#{uri.host}:#{uri.port}"
  end

  defp put_cookie(cookies, header) do
    [pair | attrs] = header |> String.split(";") |> Enum.map(&String.trim/1)
    [name, value] = String.split(pair, "=", parts: 2)
    attrs = Enum.map(attrs, &String.downcase/1)

    if value == "" or "max-age=0" in attrs,
      do: Map.delete(cookies, name),
      else: Map.put(cookies, name, %{value: value, secure: "secure" in attrs})
  end

  defp login_form(body),
    do: body |> LazyHTML.from_document() |> LazyHTML.query("form#kc-form-login")

  defp login_form!(page) do
    if not login_form?(page),
      do: raise("Keycloak gave no login form (status #{page.status}): #{page_text(page)}")

    form = login_form(page.body)
    [action] = LazyHTML.attribute(form, "action")

    fields =
      for input <- LazyHTML.query(form, "input[name]"), into: %{} do
        [name] = LazyHTML.attribute(input, "name")
        {name, input |> LazyHTML.attribute("value") |> List.first() || ""}
      end

    {action, fields}
  end

  defp page_text(page) do
    page.body
    |> LazyHTML.from_document()
    |> LazyHTML.query("#kc-page-title, #kc-error-message")
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
  end
end
