defmodule MqttLens.Config do
  @moduledoc """
  Fail-closed startup configuration.

  `load!/2` checks the non-secret settings (parsed `mqtt-lens.toml`, string keys)
  and reads the secrets from files. On any problem it raises
  `MqttLens.Config.Error`, so the application does not start.

  Spec: architecture/deployment.md#configuration-and-secrets.
  """

  require Logger

  import Bitwise

  alias MqttLens.Authz.Role
  alias MqttLens.Config.Files

  defmodule Error do
    @moduledoc "Raised when the startup configuration is not valid."
    defexception [:message]

    @impl true
    def exception(message) when is_binary(message), do: %__MODULE__{message: message}
  end

  @top_keys ~w(public_host check_origin trusted_proxies oidc roles broker limits publish)
  @oidc_keys ~w(issuer insecure_http_issuer client_id client_secret_file scopes groups_claim
                groups_source logout)
  @secret_names ~w(secret_key_base signing_salt encryption_salt)
  @min_secret_key_base_bytes 64
  @min_salt_bytes 8

  @host_re ~r/\A[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\z/
  @origin_re ~r|\Ahttps://([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)(?::(\d{1,5}))?\z|
  @issuer_re ~r|\A(https?)://([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)(?::(\d{1,5}))?(?:/[^\s\x00-\x1f\x7f]*)?\z|

  @doc """
  Validate `settings` and read the secrets from `secrets_dir`.

  Returns a map with `:secret_key_base`, `:signing_salt`, `:encryption_salt`,
  `:check_origin`, `:public_host`, `:trusted_proxies` (list of
  `{network_address, prefix_length}`, default `[]`), `:issuer`, `:issuer_origin`
  and `:insecure_http_issuer` (boolean, default `false`). An `http://` issuer is
  valid only when `oidc.insecure_http_issuer` is `true`.

  The `publish` list of a role (features/publish.md, P2.1 and P2.2) stays in
  `:roles` only with `publish.enabled = true`. A list that is not empty stops the
  start with no `[publish]` table, or with a table that has no `enabled` key.
  `MqttLens.Config.Publish` checks the table.
  """
  @spec load!(map(), Path.t()) :: map()
  def load!(settings, secrets_dir) when is_map(settings) do
    {secrets, secret_errors} = read_secrets(secrets_dir)

    {roles, role_errors} = build_roles(settings["roles"], publish_state(settings))

    {trusted_proxies, proxy_errors} = build_trusted_proxies(settings)

    errors =
      unknown_key_errors(settings, @top_keys, "") ++
        public_host_errors(settings) ++
        check_origin_errors(settings) ++
        proxy_errors ++
        issuer_errors(settings) ++
        secret_errors ++
        publish_table_errors(settings) ++
        role_errors

    case errors do
      [] ->
        issuer = settings["oidc"]["issuer"]

        Map.merge(secrets, %{
          live_view_salt: live_view_salt(secrets.signing_salt),
          check_origin: settings["check_origin"],
          public_host: settings["public_host"],
          trusted_proxies: trusted_proxies,
          issuer: issuer,
          issuer_origin: origin(issuer),
          insecure_http_issuer: settings["oidc"]["insecure_http_issuer"] == true,
          roles: without_publish(roles, publish_state(settings))
        })

      errors ->
        raise Error, "invalid configuration:\n" <> Enum.map_join(errors, "\n", &("  - " <> &1))
    end
  end

  def load!(_settings, _secrets_dir), do: raise(Error, "settings must be a table")

  # A separate salt for LiveView, derived from the signing salt, so it is not
  # the same as the session salt and no fourth secret file is needed.
  defp live_view_salt(signing_salt) do
    :hmac
    |> :crypto.mac(:sha256, signing_salt, "mqtt-lens live_view signing salt")
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Read a settings file. Only a small TOML subset is supported: `[table]`
  headers, `[[roles]]` array-of-tables headers (no other `[[x]]`) and `key = value` lines where the value is a string, boolean,
  number or array of these in JSON syntax. Duplicate keys or tables, a table
  header over a value, and other value types raise `Error`. A missing or unreadable file raises.
  A key `roles` before the first `[[roles]]` header defines `roles` twice and raises.

  A `#` outside a string after a value starts a comment to the end of the line, as in TOML.
  Thus `deny = ["secret/"]#"]` gives the one filter `secret/`.
  """
  # The path comes from operator config (an env var), not from a request.
  @spec read_settings!(Path.t()) :: map()
  def read_settings!(path) do
    case Files.read(path) do
      {:ok, content} ->
        parse_settings!(content, path)

      {:error, reason} ->
        raise Error, "config file #{path} cannot be read: #{:file.format_error(reason)}"
    end
  end

  defp parse_settings!(content, path) do
    {settings, _section} =
      content
      |> String.split(["\r\n", "\n"])
      |> Enum.with_index(1)
      |> Enum.reduce({%{}, nil}, fn {line, number}, {settings, section} ->
        parse_line(String.trim(line), settings, section, "#{path}:#{number}")
      end)

    settings
  end

  defp parse_line("", settings, section, _where), do: {settings, section}
  defp parse_line("#" <> _comment, settings, section, _where), do: {settings, section}

  defp parse_line("[[" <> _ = line, settings, _section, where) do
    case Regex.run(~r/\A\[\[([A-Za-z0-9_-]+)\]\]\z/, line) do
      [_, "roles"] ->
        case settings do
          # A value of a key `roles` never holds a table, so this list is from headers.
          %{"roles" => [%{} | _] = list} ->
            {Map.put(settings, "roles", list ++ [%{}]), :roles_array}

          %{"roles" => _} ->
            raise Error, "#{where}: roles is defined twice"

          _ ->
            {Map.put(settings, "roles", [%{}]), :roles_array}
        end

      [_, name] ->
        raise Error, "#{where}: unsupported table header [[#{name}]] (only [[roles]] is allowed)"

      _ ->
        raise Error, "#{where}: unsupported table header"
    end
  end

  defp parse_line("[" <> _ = line, settings, _section, where) do
    case Regex.run(~r/\A\[([A-Za-z0-9_-]+)\]\z/, line) do
      [_, name] ->
        if Map.has_key?(settings, name),
          do: raise(Error, "#{where}: #{name} is defined twice"),
          else: {Map.put(settings, name, %{}), name}

      _ ->
        raise Error, "#{where}: unsupported table header"
    end
  end

  defp parse_line(line, settings, section, where) do
    with [_, key, value_text] <- Regex.run(~r/\A([A-Za-z0-9_-]+)\s*=\s*(.+)\z/, line),
         {:ok, value} <- JSON.decode(strip_comment(value_text)),
         true <- simple_value?(value) do
      {put_value(settings, section, key, value, where), section}
    else
      _ -> raise Error, "#{where}: unsupported or invalid syntax"
    end
  end

  # A `#` outside a JSON string starts a comment to the end of the line.
  defp strip_comment(text), do: strip_comment(text, text, 0, false)

  defp strip_comment(text, "", _n, _in_string), do: text

  defp strip_comment(text, <<"\\", _escaped, rest::binary>>, n, true),
    do: strip_comment(text, rest, n + 2, true)

  defp strip_comment(text, <<"\"", rest::binary>>, n, in_string),
    do: strip_comment(text, rest, n + 1, not in_string)

  defp strip_comment(text, <<"#", _::binary>>, n, false),
    do: text |> binary_part(0, n) |> String.trim_trailing()

  defp strip_comment(text, <<_, rest::binary>>, n, in_string),
    do: strip_comment(text, rest, n + 1, in_string)

  defp simple_value?(value) when is_binary(value) or is_boolean(value) or is_number(value),
    do: true

  defp simple_value?(list) when is_list(list),
    do: Enum.all?(list, &(is_binary(&1) or is_boolean(&1) or is_number(&1)))

  defp simple_value?(_), do: false

  defp put_value(settings, nil, key, value, where) do
    if Map.has_key?(settings, key),
      do: raise(Error, "#{where}: #{key} is defined twice"),
      else: Map.put(settings, key, value)
  end

  defp put_value(settings, :roles_array, key, value, where) do
    {role, rest} = List.pop_at(settings["roles"], -1)

    if Map.has_key?(role, key),
      do: raise(Error, "#{where}: roles.#{key} is defined twice"),
      else: Map.put(settings, "roles", rest ++ [Map.put(role, key, value)])
  end

  defp put_value(settings, section, key, value, where) do
    if Map.has_key?(settings[section], key),
      do: raise(Error, "#{where}: #{section}.#{key} is defined twice"),
      else: put_in(settings, [section, key], value)
  end

  # The same text as MqttLens.Config.Publish, so Startup reports it one time.
  defp publish_table_errors(%{"publish" => table}) when not is_map(table),
    do: ["publish must be a table"]

  defp publish_table_errors(_settings), do: []

  # `:on` and `:off` are an explicit `enabled` value, or a value that is an error
  # of MqttLens.Config.Publish or of publish_table_errors/1.
  defp publish_state(%{"publish" => %{"enabled" => true}}), do: :on
  defp publish_state(%{"publish" => %{"enabled" => _}}), do: :off
  defp publish_state(%{"publish" => %{}}), do: :no_enabled_key
  defp publish_state(%{"publish" => _}), do: :off
  defp publish_state(_settings), do: :no_table

  # Without `enabled = true`, no role gives a permission to send.
  defp without_publish(roles, :on), do: roles
  defp without_publish(roles, _state), do: Enum.map(roles, &%{&1 | publish: []})

  defp build_roles(nil, _state), do: {[], []}

  defp build_roles(list, state) when is_list(list) do
    results =
      list
      |> Enum.with_index(1)
      |> Enum.map(fn {entry, index} -> build_role(entry, index, state) end)

    roles = for {:ok, role} <- results, do: role
    errors = for {:error, message} <- results, do: message
    {roles, errors ++ duplicate_name_errors(roles)}
  end

  defp build_roles(_, _state), do: {[], ["roles must be a list of [[roles]] tables"]}

  defp build_role(entry, index, state) when is_map(entry) do
    label = role_label(entry, index)

    case publish_stop(entry, state) do
      :ok -> new_role(entry, label)
      {:error, message} -> {:error, "role #{label}: #{message}"}
    end
  end

  defp build_role(_entry, index, _state), do: {:error, "role ##{index}: must be a table"}

  # A publish list that is not empty needs an explicit `publish.enabled`, so an
  # operator cannot think that sending works. The text does not show the value.
  defp publish_stop(%{"publish" => []}, _state), do: :ok

  defp publish_stop(%{"publish" => _}, :no_table),
    do: {:error, "bad_keys: publish is not available with no [publish] table"}

  defp publish_stop(%{"publish" => _}, :no_enabled_key),
    do: {:error, "bad_keys: publish needs an explicit publish.enabled in the [publish] table"}

  defp publish_stop(_entry, _state), do: :ok

  defp new_role(entry, label) do
    case Role.new(Map.put_new(entry, "deny", [])) do
      {:ok, %{groups: []}} -> {:error, "role #{label}: groups must not be empty"}
      {:ok, role} -> {:ok, role}
      {:error, reason} -> {:error, "role #{label}: #{inspect(reason)}"}
    end
  end

  # An empty or very long name is not useful in the text: the number is enough.
  defp role_label(%{"name" => name}, index) when is_binary(name) and byte_size(name) in 1..256,
    do: inspect(name) <> " (##{index})"

  defp role_label(_entry, index), do: "##{index}"

  defp duplicate_name_errors(roles) do
    roles
    |> Enum.frequencies_by(& &1.name)
    |> Enum.filter(fn {_name, count} -> count > 1 end)
    |> Enum.map(fn {name, _count} -> "role #{inspect(name)}: duplicate role name" end)
  end

  defp unknown_key_errors(map, allowed, prefix) do
    for key <- Map.keys(map), key not in allowed do
      "unknown setting #{prefix}#{inspect_key(key)}"
    end
  end

  defp inspect_key(key) when is_binary(key), do: key
  defp inspect_key(key), do: inspect(key)

  defp public_host_errors(%{"public_host" => host}) do
    if is_binary(host) and Regex.match?(@host_re, host),
      do: [],
      else: ["public_host must be a host name"]
  end

  defp public_host_errors(_), do: ["public_host is missing"]

  defp check_origin_errors(%{"check_origin" => [_ | _] = origins} = settings) do
    bad =
      for origin <- origins, not valid_origin?(origin) do
        "check_origin entry #{inspect(origin)} is not an exact https:// origin " <>
          "(scheme, host, optional port 1-65535; no wildcard, no path)"
      end

    bad ++ public_host_origin_errors(settings, origins)
  end

  defp check_origin_errors(%{"check_origin" => _}),
    do: ["check_origin must be a non-empty list of exact https:// origins"]

  defp check_origin_errors(_), do: ["check_origin is missing"]

  defp valid_origin?(origin) when is_binary(origin), do: valid_port_match?(@origin_re, origin)
  defp valid_origin?(_), do: false

  defp valid_port_match?(re, string) do
    case Regex.run(re, string) do
      nil -> false
      [_, _host] -> true
      [_, _host, port] -> port_ok?(port)
    end
  end

  defp port_ok?(port) do
    String.to_integer(port) in 1..65_535
  end

  defp public_host_origin_errors(%{"public_host" => host}, origins) when is_binary(host) do
    present? =
      Enum.any?(origins, fn origin ->
        is_binary(origin) and match?([_, ^host | _], Regex.run(@origin_re, origin))
      end)

    if present?,
      do: [],
      else: ["check_origin has no entry for https://#{host} (the public_host)"]
  end

  defp public_host_origin_errors(_, _), do: []

  # The reverse proxies that are trusted for X-Forwarded-For
  # (features/web-security.md, "Request limits"). The default trusts no proxy.
  defp build_trusted_proxies(settings) do
    case Map.get(settings, "trusted_proxies", []) do
      list when is_list(list) ->
        results = Enum.map(list, &parse_cidr/1)

        {for({:ok, cidr} <- results, do: cidr), for({:error, message} <- results, do: message)}

      _ ->
        {[], ["trusted_proxies must be a list of CIDR strings"]}
    end
  end

  defp parse_cidr(entry) do
    with true <- is_binary(entry),
         [address, prefix_text] <- :binary.split(entry, "/"),
         # No zone ID ("%"): a network has none.
         true <- Regex.match?(~r/\A[0-9A-Fa-f:.]+\z/, address),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(address)),
         true <- Regex.match?(~r/\A[0-9]{1,3}\z/, prefix_text),
         prefix = String.to_integer(prefix_text),
         :ok <- check_network(ip, prefix) do
      {:ok, {ip, prefix}}
    else
      {:error, reason} when is_binary(reason) -> cidr_error(entry, reason)
      _ -> cidr_error(entry, "is not a CIDR (<IP address>/<prefix length>)")
    end
  end

  defp cidr_error(entry, reason),
    do: {:error, "trusted_proxies entry #{inspect(entry)} #{reason}"}

  # A mapped network is an other form of an IPv4 network (::ffff:0:0/96 is
  # 0.0.0.0/0), and the client IP rule sees mapped addresses as IPv4.
  defp check_network({0, 0, 0, 0, 0, 0xFFFF, _, _}, _prefix),
    do: {:error, "is an IPv4-mapped IPv6 network; write the IPv4 CIDR"}

  defp check_network(_ip, 0), do: {:error, "has the prefix 0, which trusts each client"}

  defp check_network(ip, prefix) do
    {part_bits, bits} = if tuple_size(ip) == 4, do: {8, 32}, else: {16, 128}

    value =
      ip |> Tuple.to_list() |> Enum.reduce(0, fn part, acc -> acc <<< part_bits ||| part end)

    cond do
      prefix > bits -> {:error, "has a prefix length above #{bits}"}
      (value &&& (1 <<< (bits - prefix)) - 1) != 0 -> {:error, "has host bits that are not 0"}
      true -> :ok
    end
  end

  @doc false
  # Checks of the [oidc] table (keys and issuer) that MqttLens.Config.Oidc shares.
  @spec oidc_table_errors(map()) :: [String.t()]
  def oidc_table_errors(settings), do: issuer_errors(settings)

  defp issuer_errors(%{"oidc" => %{} = oidc}) do
    insecure = Map.get(oidc, "insecure_http_issuer", false)

    unknown_key_errors(oidc, @oidc_keys, "oidc.") ++
      insecure_key_errors(insecure) ++
      case oidc do
        %{"issuer" => issuer} -> issuer_value_errors(issuer, insecure == true)
        _ -> ["oidc.issuer is missing"]
      end
  end

  defp issuer_errors(%{"oidc" => _}), do: ["oidc must be a table with an issuer"]
  defp issuer_errors(_), do: ["oidc is missing (oidc.issuer is required)"]

  defp insecure_key_errors(value) when is_boolean(value), do: []
  defp insecure_key_errors(_), do: ["oidc.insecure_http_issuer must be a boolean"]

  defp issuer_value_errors(issuer, insecure?) do
    case is_binary(issuer) && Regex.run(@issuer_re, issuer) do
      [_, "http" | _] when not insecure? ->
        [
          "oidc.issuer must be an https:// URL; an http:// issuer is valid only when " <>
            "oidc.insecure_http_issuer is true (test and development only)"
        ]

      [_, _scheme, _host] ->
        []

      [_, _scheme, _host, port] ->
        if port_ok?(port), do: [], else: [issuer_format_error()]

      _ ->
        [issuer_format_error()]
    end
  end

  defp issuer_format_error do
    "oidc.issuer must be an https:// URL with a plain host, " <>
      "an optional port 1-65535, and no user info or control characters"
  end

  defp origin(issuer) do
    case Regex.run(@issuer_re, issuer) do
      [_, scheme, host] -> scheme <> "://" <> host
      [_, "https", host, "443"] -> "https://" <> host
      [_, "http", host, "80"] -> "http://" <> host
      [_, scheme, host, port] -> "#{scheme}://#{host}:#{String.to_integer(port)}"
    end
  end

  @doc """
  Log the startup warning when `insecure_http_issuer` is true. It logs nothing
  when the key is false. The text is fixed and has no config value.
  """
  @spec log_startup_warning(map()) :: :ok
  def log_startup_warning(%{insecure_http_issuer: true}) do
    # The event key is for log handlers; the console format does not print it.
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.error(
      "INSECURE: oidc.insecure_http_issuer is true. The OIDC traffic may run " <>
        "without TLS. An attacker on the network can read and change the tokens. " <>
        "This is unsafe. Do not use it in production.",
      event: :oidc_insecure_http_issuer
    )
  end

  def log_startup_warning(_config), do: :ok

  defp read_secrets(dir) do
    if Files.dir?(dir) do
      results = Map.new(@secret_names, &{&1, read_secret(dir, &1)})

      secrets =
        for {name, {:ok, value}} <- results, into: %{}, do: {String.to_existing_atom(name), value}

      errors = for {_name, {:error, message}} <- results, do: message
      {secrets, errors}
    else
      {%{}, ["secrets directory #{dir} does not exist"]}
    end
  end

  # `dir` is operator config and `name` is one of a fixed list.
  defp read_secret(dir, name) do
    case Files.read_in(dir, name) do
      {:ok, content} -> check_secret(name, String.trim(content))
      {:error, _} -> {:error, "secret #{name} is missing or unreadable"}
    end
  end

  defp check_secret(name, ""), do: {:error, "secret #{name} is empty"}

  defp check_secret("secret_key_base", value) when byte_size(value) < @min_secret_key_base_bytes,
    do: {:error, "secret secret_key_base must be at least #{@min_secret_key_base_bytes} bytes"}

  defp check_secret(name, value)
       when name in ["signing_salt", "encryption_salt"] and byte_size(value) < @min_salt_bytes,
       do: {:error, "secret #{name} must be at least #{@min_salt_bytes} bytes"}

  defp check_secret(_name, value), do: {:ok, value}
end
