defmodule MqttLens.Config.Oidc do
  @moduledoc """
  The `[oidc]` table of `mqtt-lens.toml`, the client secret file, the redirect
  URI of the app and the LiveView `check_origin` list.

  `load!/2` takes the parsed settings (string keys) and the endpoint `url`
  config (keyword list with `:scheme`, `:host`, `:port` and an optional
  `:path`). It returns a map with `issuer`, `insecure_http_issuer`,
  `client_id`, `client_secret`, `scopes`, `groups_claim`, `groups_source`,
  `logout` and `redirect_uri`. The `client_secret` is a 0-arity function that
  returns the trimmed file content, so neither `inspect/1` nor the Erlang `~p`
  format shows it. On any problem it raises `MqttLens.Config.Error` with all
  errors in one message. A message never has the content of the secret file.

  Spec: features/oidc-login.md (config values, redirect URI, test exception),
  features/web-security.md (T9), architecture/deployment.md.
  """

  alias MqttLens.Config
  alias MqttLens.Config.Error
  alias MqttLens.Config.Files

  @loopback_hosts ["localhost", "127.0.0.1"]
  @groups_sources ["id_token", "userinfo"]
  @logouts ["auto", "local"]
  @callback_path "/auth/callback"
  @loopback_redirect_re Regex.compile!(
                          "\\A(http://(?:localhost|127\\.0\\.0\\.1)(?::\\d{1,5})?)/auth/callback\\z"
                        )

  @doc "Validate the `[oidc]` table and read the client secret file."
  @spec load!(map(), keyword()) :: map()
  def load!(settings, url) when is_map(settings) do
    case Map.fetch(settings, "oidc") do
      {:ok, %{} = table} -> build!(table, url)
      _ -> settings |> Config.oidc_table_errors() |> fail!()
    end
  end

  def load!(_settings, _url), do: fail!(["settings must be a table"])

  @doc """
  Return the `check_origin` list for the LiveView socket. It is the checked
  TOML list. When `insecure_http_issuer` is true and the redirect URI is an
  http loopback URI, the one exact origin of the redirect URI is added.
  """
  @spec check_origin([String.t()], map()) :: [String.t()]
  def check_origin(origins, %{insecure_http_issuer: true, redirect_uri: redirect_uri}) do
    case Regex.run(@loopback_redirect_re, redirect_uri) do
      [_, origin] -> origins ++ [origin]
      _ -> origins
    end
  end

  def check_origin(origins, _oidc), do: origins

  defp build!(table, url) do
    insecure? = Map.get(table, "insecure_http_issuer", false) == true
    {secret, secret_errors} = client_secret(table)
    {redirect_uri, redirect_errors} = redirect_uri(url, insecure?)

    errors =
      Config.oidc_table_errors(%{"oidc" => table}) ++
        client_id_errors(table) ++
        scopes_errors(table) ++
        groups_claim_errors(table) ++
        enum_errors(table, "groups_source", @groups_sources) ++
        enum_errors(table, "logout", @logouts) ++
        secret_errors ++
        redirect_errors

    if errors != [], do: fail!(errors)

    %{
      issuer: table["issuer"],
      insecure_http_issuer: insecure?,
      client_id: table["client_id"],
      client_secret: secret,
      scopes: Map.get(table, "scopes", ["openid"]),
      groups_claim: Map.get(table, "groups_claim", "groups"),
      groups_source: Map.get(table, "groups_source", "id_token"),
      logout: Map.get(table, "logout", "auto"),
      redirect_uri: redirect_uri
    }
  end

  defp fail!(errors),
    do: raise(Error, "invalid configuration:\n" <> Enum.map_join(errors, "\n", &("  - " <> &1)))

  defp client_id_errors(%{"client_id" => id}) when is_binary(id) and id != "", do: []
  defp client_id_errors(%{"client_id" => _}), do: ["oidc.client_id must be a non-empty string"]
  defp client_id_errors(_), do: ["oidc.client_id is missing"]

  defp scopes_errors(%{"scopes" => scopes}) do
    if is_list(scopes) and Enum.all?(scopes, &is_binary/1) and "openid" in scopes,
      do: [],
      else: ["oidc.scopes must be a list of strings that has \"openid\""]
  end

  defp scopes_errors(_), do: []

  defp groups_claim_errors(%{"groups_claim" => claim}) when is_binary(claim) and claim != "",
    do: []

  defp groups_claim_errors(%{"groups_claim" => _}),
    do: ["oidc.groups_claim must be a non-empty string"]

  defp groups_claim_errors(_), do: []

  defp enum_errors(table, key, allowed) do
    case table do
      %{^key => value} ->
        if value in allowed,
          do: [],
          else: ["oidc.#{key} must be one of: " <> Enum.join(allowed, ", ")]

      _ ->
        []
    end
  end

  # The messages never have the file content.
  defp client_secret(%{"client_secret_file" => path}) when is_binary(path) and path != "" do
    case Files.read(path) do
      {:ok, content} ->
        trimmed_secret(String.trim(content))

      {:error, reason} ->
        {nil, ["oidc.client_secret_file cannot be read: #{:file.format_error(reason)}"]}
    end
  end

  defp client_secret(%{"client_secret_file" => _}),
    do: {nil, ["oidc.client_secret_file must be a non-empty string"]}

  defp client_secret(_), do: {nil, ["oidc.client_secret_file is missing"]}

  defp trimmed_secret(""), do: {nil, ["oidc.client_secret_file is empty"]}
  defp trimmed_secret(secret), do: {fn -> secret end, []}

  defp redirect_uri(url, insecure?) do
    scheme = url[:scheme]
    host = url[:host]
    path = path_prefix(url[:path])

    cond do
      not (is_binary(host) and host != "") ->
        {nil, ["redirect URI: the endpoint url has no host"]}

      scheme == "https" ->
        {build_uri("https", host, url[:port], 443, path), []}

      scheme == "http" and insecure? and host in @loopback_hosts and path == "" ->
        {build_uri("http", host, url[:port], 80, path), []}

      true ->
        {nil,
         [
           "redirect URI must be https://<host>/auth/callback; an http redirect URI " <>
             "is valid only for localhost or 127.0.0.1 with no path when " <>
             "oidc.insecure_http_issuer is true"
         ]}
    end
  end

  defp path_prefix(path) when is_binary(path), do: String.trim_trailing(path, "/")
  defp path_prefix(_), do: ""

  defp build_uri(scheme, host, port, default, path) do
    port_part = if port in [nil, default], do: "", else: ":#{port}"
    "#{scheme}://#{host}#{port_part}#{path}#{@callback_path}"
  end
end
