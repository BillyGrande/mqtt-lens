defmodule MqttLens.Config.Publish do
  @moduledoc """
  The `[publish]` table of `mqtt-lens.toml` and the `mqtt_publish_password` secret.

  `load!/2` takes all parsed settings (string keys) and the secrets directory. It
  returns a map with `enabled`, `anonymous`, `username`, `password`, `client_id`,
  `allowed_topics`, `send_window_minutes`, `require_fresh_login`,
  `max_payload_bytes`, `user_events_per_minute` and `total_sends_per_minute`.
  The `password` is a 0-arity function, or `nil` when sending is off or the send
  connection is anonymous. On any problem it raises `MqttLens.Config.Error` with
  all errors in one message. A message never has a value of a setting or of a
  secret.

  Sending is not in the app, so `enabled = true` always stops the start
  (features/publish.md, P2.7). Only a test build can go past this stop, with a
  value that is fixed at compile time. No setting and no environment variable
  changes it. `check_start!/1` is the second check, for the value of the app env:
  in `config/runtime.exs` and at the start of the application.

  `MqttLens.Config` checks the `publish` lists of the roles.

  Spec: features/publish.md, section 2.
  """

  require Logger

  alias MqttLens.Authz.Topic
  alias MqttLens.Config.Broker
  alias MqttLens.Config.Error
  alias MqttLens.Config.Files

  @past_stop Application.compile_env(:mqtt_lens, :publish_past_stop, false) == true

  @stop "publish.enabled = true is not available"

  @keys ~w(enabled anonymous username client_id allowed_topics send_window_minutes
           require_fresh_login max_payload_bytes user_events_per_minute total_sends_per_minute)
  @booleans ~w(enabled anonymous require_fresh_login)
  # Key of the file, key of the result, default, range.
  @integers [
    {"send_window_minutes", :send_window_minutes, 15, 1..60},
    {"max_payload_bytes", :max_payload_bytes, 4096, 1..16_384},
    {"user_events_per_minute", :user_events_per_minute, 20, 2..120},
    {"total_sends_per_minute", :total_sends_per_minute, 30, 1..600}
  ]
  @client_id_re ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @max_username_bytes 256
  @max_filters 32
  @max_anonymous_topics 16
  @password_file "mqtt_publish_password"

  @doc "Validate the `[publish]` table. It always raises for `enabled = true`."
  @spec load!(map(), Path.t()) :: map()
  def load!(settings, secrets_dir), do: load(settings, secrets_dir, [@stop])

  if @past_stop do
    @doc "`load!/2` without the stop. Only a test build has this function."
    @spec load_past_stop!(map(), Path.t()) :: map()
    def load_past_stop!(settings, secrets_dir), do: load(settings, secrets_dir, [])
  end

  @doc """
  The check of the value of the app env. A flag of the VM can set this value with
  no loader. Thus a release accepts only no value or `enabled: false`.
  """
  @spec check_start!(term()) :: :ok
  if @past_stop do
    def check_start!(_publish), do: :ok
  else
    def check_start!(nil), do: :ok
    def check_start!(%{enabled: false}), do: :ok
    def check_start!(_publish), do: fail!([@stop])
  end

  @doc """
  Log the startup warning when sending is on and the send connection is
  anonymous. It logs nothing else. The two texts are fixed and have no config
  value.
  """
  @spec log_startup_warning(map(), map()) :: :ok
  def log_startup_warning(%{enabled: true, anonymous: true}, broker) do
    # The event key is for log handlers; the console format does not print it.
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.warning(warning_text(broker), event: :publish_anonymous)
  end

  def log_startup_warning(_publish, _broker), do: :ok

  defp warning_text(broker) do
    text =
      "INSECURE: the send connection to the broker has no username and no password. " <>
        "The checks of this app are the only control of what it sends."

    case broker do
      %{tls: true} ->
        text

      _ ->
        text <>
          " The connection is not encrypted: a person on the network path can read " <>
          "and change the messages."
    end
  end

  # `stop` holds the line of the stop, or nothing.
  defp load(settings, secrets_dir, stop) do
    table =
      case settings do
        %{"publish" => table} when is_map(table) -> table
        %{"publish" => _} -> fail!(["publish must be a table"])
        _ -> %{}
      end

    on? = table["enabled"] == true
    anonymous? = table["anonymous"] == true
    broker = table_of(settings, "broker")
    read_id = read_client_id(broker, settings, secrets_dir)
    client_id = Map.get_lazy(table, "client_id", fn -> send_client_id(read_id) end)

    {password, secret_errors} =
      if on?, do: password(secrets_dir, anonymous?), else: {nil, []}

    combination_errors =
      if on? do
        stop ++
          role_errors(settings) ++
          anonymous_errors(table, broker, anonymous?) ++
          same_user_errors(table, broker, anonymous?) ++
          same_id_errors(read_id, client_id) ++
          topics_mode_errors(table, anonymous?) ++
          issuer_errors(table_of(settings, "oidc")) ++
          tls_errors(broker, anonymous?) ++
          secret_errors
      else
        []
      end

    case table_errors(table) ++ combination_errors do
      [] -> result(table, on?, anonymous?, password, client_id)
      errors -> fail!(errors)
    end
  end

  defp result(table, on?, anonymous?, password, client_id) do
    integers =
      Map.new(@integers, fn {key, name, default, _range} ->
        {name, Map.get(table, key, default)}
      end)

    Map.merge(integers, %{
      enabled: on?,
      anonymous: anonymous?,
      username: table["username"],
      password: password,
      client_id: client_id,
      allowed_topics: Map.get(table, "allowed_topics", []),
      require_fresh_login: Map.get(table, "require_fresh_login", false)
    })
  end

  defp fail!(errors),
    do: raise(Error, "invalid configuration:\n" <> Enum.map_join(errors, "\n", &("  - " <> &1)))

  # A table that is missing or wrong is an error of its own loader.
  defp table_of(settings, name) do
    case settings do
      %{^name => table} when is_map(table) -> table
      _ -> nil
    end
  end

  # --- each key, also with enabled = false ------------------------------------------------

  defp table_errors(table) do
    unknown =
      for key <- Map.keys(table), key not in @keys do
        "unknown setting publish.#{if is_binary(key), do: key, else: inspect(key)}"
      end

    booleans =
      for key <- @booleans, Map.has_key?(table, key), not is_boolean(table[key]) do
        "publish.#{key} must be a boolean"
      end

    integers =
      for {key, _name, _default, min..max//_ = range} <- @integers,
          Map.has_key?(table, key),
          not (is_integer(table[key]) and table[key] in range) do
        "publish.#{key} must be an integer from #{min} to #{max}"
      end

    unknown ++
      booleans ++
      integers ++
      username_errors(table) ++
      client_id_errors(table) ++
      topics_errors(table)
  end

  defp username_errors(%{"username" => name}) do
    if is_binary(name) and byte_size(name) in 1..@max_username_bytes and String.valid?(name) and
         not Regex.match?(~r/\p{Cc}/u, name) do
      []
    else
      [
        "publish.username must be 1 to #{@max_username_bytes} bytes of valid UTF-8 " <>
          "with no control characters"
      ]
    end
  end

  defp username_errors(_table), do: []

  defp client_id_errors(%{"client_id" => id}) do
    if is_binary(id) and Regex.match?(@client_id_re, id),
      do: [],
      else: ["publish.client_id must be 1 to 64 bytes of A-Z a-z 0-9 _ -"]
  end

  defp client_id_errors(_table), do: []

  # An empty list and the rules of a mode are only for enabled = true.
  defp topics_errors(%{"allowed_topics" => topics}) when is_list(topics) do
    cond do
      length(topics) > @max_filters ->
        ["publish.allowed_topics must have 1 to #{@max_filters} entries"]

      Enum.all?(topics, &(Topic.validate_publish_filter(&1) == :ok)) ->
        []

      true ->
        [
          "publish.allowed_topics has an entry that is not valid: a topic filter " <>
            "with no #, no + as the first level and no $ at the start"
        ]
    end
  end

  defp topics_errors(%{"allowed_topics" => _}),
    do: ["publish.allowed_topics must be a list of topic filters"]

  defp topics_errors(_table), do: []

  # --- the combinations of enabled = true (P2.3) ------------------------------------------

  defp role_errors(%{"roles" => roles}) when is_list(roles) do
    if Enum.any?(roles, &match?(%{"publish" => [_ | _]}, &1)), do: [], else: [no_role_error()]
  end

  defp role_errors(_settings), do: [no_role_error()]

  defp no_role_error, do: "publish.enabled = true needs a role with a publish list"

  defp anonymous_errors(table, broker, true) do
    broker_error =
      if broker != nil and broker["anonymous"] != true,
        do: ["publish.anonymous = true needs broker.anonymous = true"],
        else: []

    username_error =
      if Map.has_key?(table, "username"),
        do: ["publish.username must not be set with publish.anonymous = true"],
        else: []

    broker_error ++ username_error
  end

  defp anonymous_errors(table, _broker, false) do
    if Map.has_key?(table, "username"),
      do: [],
      else: ["publish.username is missing with publish.anonymous = false"]
  end

  defp same_user_errors(%{"username" => name}, %{"username" => name}, false),
    do: ["publish.username must not be equal to broker.username"]

  defp same_user_errors(_table, _broker, _anonymous?), do: []

  defp same_id_errors(id, id) when is_binary(id),
    do: ["publish.client_id must not be equal to the client ID of the read connection"]

  defp same_id_errors(_read_id, _client_id), do: []

  defp topics_mode_errors(table, anonymous?) do
    case Map.fetch(table, "allowed_topics") do
      :error ->
        ["publish.allowed_topics is missing (it is required with publish.enabled = true)"]

      {:ok, []} ->
        ["publish.allowed_topics must have 1 to #{@max_filters} entries"]

      # A list that is not valid has its line from topics_errors/1.
      {:ok, topics} ->
        if anonymous? and topics_errors(table) == [] and not exact_names?(topics),
          do: [
            "publish.allowed_topics with publish.anonymous = true must be 1 to " <>
              "#{@max_anonymous_topics} exact topic names, with no wildcard"
          ],
          else: []
    end
  end

  defp exact_names?(topics) do
    length(topics) <= @max_anonymous_topics and
      Enum.all?(topics, &(Topic.validate_topic(&1) == :ok))
  end

  defp issuer_errors(%{"insecure_http_issuer" => true}),
    do: ["oidc.insecure_http_issuer must not be true with publish.enabled = true"]

  defp issuer_errors(_oidc), do: []

  defp tls_errors(broker, false) when is_map(broker) do
    if broker["tls"] == true,
      do: [],
      else: ["publish.anonymous = false needs broker.tls = true"]
  end

  defp tls_errors(_broker, _anonymous?), do: []

  # "Exists" is File.lstat/1 that does not return {:error, :enoent}. The content
  # is never put in a message.
  defp password(secrets_dir, true) do
    case File.lstat(Path.join(secrets_dir, @password_file)) do
      {:error, :enoent} ->
        {nil, []}

      # It exists, or the check is not possible.
      _ ->
        {nil, ["#{@password_file} must not exist with publish.anonymous = true"]}
    end
  end

  defp password(secrets_dir, false) do
    case Files.read(Path.join(secrets_dir, @password_file)) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> {nil, ["secret #{@password_file} is empty"]}
          text -> {fn -> text end, []}
        end

      {:error, _} ->
        {nil, ["secret #{@password_file} is missing or unreadable"]}
    end
  end

  # --- the client IDs ----------------------------------------------------------------------

  # The default is in MqttLens.Config.Broker only. When the [broker] table is not
  # valid, that loader reports it and there is no ID to compare.
  defp read_client_id(%{"client_id" => id}, _settings, _secrets_dir) when is_binary(id), do: id

  defp read_client_id(_broker, settings, secrets_dir) do
    Broker.load!(settings, secrets_dir).client_id
  rescue
    Error -> nil
  end

  defp send_client_id(nil), do: nil
  defp send_client_id(read), do: binary_part(read, 0, min(60, byte_size(read))) <> "-pub"
end
