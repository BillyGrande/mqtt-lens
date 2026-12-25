defmodule MqttLens.Config.Broker do
  @moduledoc """
  The `[broker]` table of `mqtt-lens.toml` and the `mqtt_password` secret.

  `load!/2` takes the parsed settings (string keys) and the secrets directory.
  It returns a map with `host`, `port`, `tls`, `ca_file`, `anonymous`,
  `username`, `password`, `protocol_version`, `client_id` and `subscribe_roots`.
  The `password` is a 0-arity function that returns the text, so neither
  `inspect/1` nor the Erlang `~p` format shows it. On any problem it raises
  `MqttLens.Config.Error` with all errors in one message. A message never has
  the content of the password file.

  Spec: features/broker-ingest.md (configuration, anonymous opt-in),
  decisions/0014-anonymous-broker-opt-in.md.
  """

  require Logger

  alias MqttLens.Authz.Topic
  alias MqttLens.Config.Error
  alias MqttLens.Config.Files

  @keys ~w(host port tls ca_file anonymous username protocol_version client_id subscribe_roots)
  @host_re ~r/\A[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\z/
  @client_id_re ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @versions ["5.0", "3.1.1"]
  @max_roots 32
  @max_username_bytes 256

  @doc "Validate the `[broker]` table and read `mqtt_password` from `secrets_dir`."
  @spec load!(map(), Path.t()) :: map()
  def load!(settings, secrets_dir) when is_map(settings) do
    case Map.fetch(settings, "broker") do
      {:ok, table} when is_map(table) -> build!(table, secrets_dir)
      {:ok, _} -> fail!(["broker must be a table"])
      :error -> fail!(["broker is missing (the [broker] table is required)"])
    end
  end

  def load!(_settings, _secrets_dir), do: fail!(["settings must be a table"])

  @doc """
  Log the startup warning when `anonymous` is true. It logs nothing when
  `anonymous` is false. The text is fixed and has no config value.
  """
  @spec log_startup_warning(map()) :: :ok
  def log_startup_warning(%{anonymous: true}) do
    # The event key is for log handlers; the console format does not print it.
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.warning(
      "INSECURE: the app connects to the broker with no authentication " <>
        "and the subscribe-only broker user control (T19) is off.",
      event: :broker_anonymous
    )
  end

  def log_startup_warning(_config), do: :ok

  defp build!(table, secrets_dir) do
    anonymous = Map.get(table, "anonymous", false)

    anonymous_errors =
      if is_boolean(anonymous), do: [], else: ["broker.anonymous must be a boolean"]

    anonymous? = anonymous == true
    tls = Map.get(table, "tls", false)
    {password, password_errors} = password(secrets_dir, anonymous?)

    errors =
      unknown_errors(table) ++
        anonymous_errors ++
        host_errors(table) ++
        username_errors(table, anonymous?) ++
        port_errors(table) ++
        tls_errors(table, tls) ++
        version_errors(table) ++
        client_id_errors(table) ++
        roots_errors(table) ++
        password_errors

    if errors == [], do: result(table, tls, anonymous?, password), else: fail!(errors)
  end

  defp result(table, tls, anonymous?, password) do
    %{
      host: table["host"],
      port: Map.get(table, "port", if(tls, do: 8883, else: 1883)),
      tls: tls,
      ca_file: table["ca_file"],
      anonymous: anonymous?,
      username: if(anonymous?, do: nil, else: table["username"]),
      password: password,
      protocol_version: Map.get(table, "protocol_version", "5.0"),
      client_id: Map.get_lazy(table, "client_id", &default_client_id/0),
      subscribe_roots: Map.get(table, "subscribe_roots", ["#"])
    }
  end

  defp fail!(errors),
    do: raise(Error, "invalid configuration:\n" <> Enum.map_join(errors, "\n", &("  - " <> &1)))

  defp unknown_errors(table) do
    for key <- Map.keys(table), key not in @keys do
      "unknown setting broker.#{if is_binary(key), do: key, else: inspect(key)}"
    end
  end

  defp host_errors(%{"host" => host}) do
    if is_binary(host) and Regex.match?(@host_re, host),
      do: [],
      else: ["broker.host must be a host name or an IPv4 address"]
  end

  defp host_errors(_), do: ["broker.host is missing"]

  defp username_errors(%{"username" => _}, true),
    do: ["broker.username must not be set with anonymous = true"]

  defp username_errors(_table, true), do: []

  defp username_errors(%{"username" => name}, false) do
    if valid_username?(name),
      do: [],
      else: [
        "broker.username must be 1 to #{@max_username_bytes} bytes of valid UTF-8 " <>
          "with no control characters"
      ]
  end

  defp username_errors(_table, false), do: ["broker.username is missing"]

  defp valid_username?(name) when is_binary(name) do
    byte_size(name) in 1..@max_username_bytes and String.valid?(name) and
      not Regex.match?(~r/\p{Cc}/u, name)
  end

  defp valid_username?(_), do: false

  defp port_errors(%{"port" => port}) do
    if is_integer(port) and port in 1..65_535,
      do: [],
      else: ["broker.port must be an integer from 1 to 65535"]
  end

  defp port_errors(_table), do: []

  defp tls_errors(table, tls) do
    tls_error = if is_boolean(tls), do: [], else: ["broker.tls must be a boolean"]

    ca_error =
      case Map.fetch(table, "ca_file") do
        :error -> []
        {:ok, file} when is_binary(file) and file != "" and tls == true -> []
        {:ok, file} when is_binary(file) and file != "" -> ["broker.ca_file needs tls = true"]
        {:ok, _} -> ["broker.ca_file must be a file path"]
      end

    tls_error ++ ca_error
  end

  defp version_errors(%{"protocol_version" => version}) when version in @versions, do: []

  defp version_errors(%{"protocol_version" => _}),
    do: ["broker.protocol_version must be \"5.0\" or \"3.1.1\""]

  defp version_errors(_), do: []

  defp client_id_errors(%{"client_id" => id}) do
    if is_binary(id) and Regex.match?(@client_id_re, id),
      do: [],
      else: ["broker.client_id must be 1 to 64 bytes of A-Z a-z 0-9 _ -"]
  end

  defp client_id_errors(_), do: []

  defp roots_errors(%{"subscribe_roots" => roots}) when is_list(roots) do
    size =
      if length(roots) in 1..@max_roots,
        do: [],
        else: ["broker.subscribe_roots must have 1 to #{@max_roots} entries"]

    bad =
      for root <- roots, not valid_root?(root) do
        "broker.subscribe_roots entry #{inspect(root)} is not a valid topic filter"
      end

    duplicates =
      if length(Enum.uniq(roots)) == length(roots),
        do: [],
        else: ["broker.subscribe_roots has a duplicate entry"]

    size ++ bad ++ duplicates
  end

  defp roots_errors(%{"subscribe_roots" => _}),
    do: ["broker.subscribe_roots must be a list of topic filters"]

  defp roots_errors(_), do: []

  defp valid_root?(root), do: is_binary(root) and Topic.validate_filter(root) == :ok

  defp default_client_id do
    host =
      case System.get_env("HOSTNAME") do
        name when is_binary(name) and name != "" ->
          name

        _ ->
          {:ok, name} = :inet.gethostname()
          to_string(name)
      end

    # One "-" for each character, not for each byte. A byte that is not valid
    # UTF-8 counts as a character.
    safe = host |> String.replace_invalid("-") |> String.replace(~r/[^A-Za-z0-9_-]/u, "-")
    full = "mqtt-lens-" <> safe
    binary_part(full, 0, min(64, byte_size(full)))
  end

  # "Exists" is File.lstat/1 that does not return {:error, :enoent}. The content
  # is not read for anonymous = true, and is never put in a message.
  defp password(secrets_dir, true) do
    case File.lstat(Path.join(secrets_dir, "mqtt_password")) do
      {:error, :enoent} -> {nil, []}
      {:ok, _} -> {nil, ["mqtt_password must not exist with broker.anonymous = true"]}
      {:error, _} -> {nil, ["mqtt_password cannot be checked (broker.anonymous = true)"]}
    end
  end

  defp password(secrets_dir, false) do
    case Files.read(Path.join(secrets_dir, "mqtt_password")) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> {nil, ["secret mqtt_password is empty"]}
          text -> {fn -> text end, []}
        end

      {:error, _} ->
        {nil, ["secret mqtt_password is missing or unreadable"]}
    end
  end
end
