defmodule MqttLens.PublishSettings do
  @moduledoc """
  Test support for the `[publish]` table (ml-orl.3): complete and valid settings for the two
  modes of sending, as `MqttLens.Config.read_settings!/1` returns them, and the secret files.

  Spec: features/publish.md, section 2. Option A is an anonymous send connection. Option B has
  a second broker user and TLS. All values are test values.
  """

  @secrets %{
    "secret_key_base" => "marker-key-base-" <> String.duplicate("k", 64),
    "signing_salt" => "marker-signing-salt",
    "encryption_salt" => "marker-encryption-salt",
    "oidc_client_secret" => "marker-client-secret",
    "mqtt_password" => "marker-read-password",
    "mqtt_publish_password" => "marker-publish-password"
  }

  @doc "The content of each secret file. No error text and no log line has one of them."
  def secrets, do: @secrets

  @doc "Write the secret files of a mode in `dir`. Returns `dir`."
  def write_secrets!(dir, mode) do
    skip = if mode == :option_a, do: ["mqtt_password", "mqtt_publish_password"], else: []
    for {name, value} <- Map.drop(@secrets, skip), do: File.write!(path(dir, name), value <> "\n")
    dir
  end

  @doc "Valid settings of a mode. `dir` has the file of the OIDC client secret."
  def settings(mode, dir) do
    {broker, publish} = tables(mode)

    %{
      "public_host" => "lens.example.org",
      "check_origin" => ["https://lens.example.org"],
      "oidc" => %{
        "issuer" => "https://id.example.org/realms/lens",
        "client_id" => "mqtt-lens",
        "client_secret_file" => path(dir, "oidc_client_secret")
      },
      "roles" => [
        %{
          "name" => "lab-tester",
          "groups" => ["/lab-testers"],
          "allow" => ["lab/test/#"],
          "publish" => ["lab/test/+/set"]
        }
      ],
      "broker" => broker,
      "publish" => publish
    }
  end

  @doc "Set one key of a table."
  def put(settings, table, key, value), do: put_in(settings, [table, key], value)

  @doc "Remove one key of a table."
  def drop(settings, table, key), do: Map.update!(settings, table, &Map.delete(&1, key))

  @doc "The settings as the text of `mqtt-lens.toml`. The same tables, with `[[roles]]` last."
  def to_toml(settings) do
    {tables, top} = Map.split(settings, ["oidc", "broker", "publish"])
    {roles, top} = Map.pop(top, "roles", [])

    Enum.join(
      [lines(top)] ++
        for({name, table} <- tables, do: "[#{name}]\n" <> lines(table)) ++
        for(role <- roles, do: "[[roles]]\n" <> lines(role)),
      "\n"
    )
  end

  defp lines(table), do: Enum.map_join(table, fn {k, v} -> "#{k} = #{JSON.encode!(v)}\n" end)

  defp path(dir, name), do: Path.join(dir, name)

  defp tables(:option_a) do
    {%{"host" => "broker.example.org", "client_id" => "lens-read", "anonymous" => true},
     %{"enabled" => true, "anonymous" => true, "allowed_topics" => ["lab/test/a/set"]}}
  end

  defp tables(:option_b) do
    {%{
       "host" => "broker.example.org",
       "client_id" => "lens-read",
       "username" => "lens-read-user",
       "tls" => true
     },
     %{
       "enabled" => true,
       "username" => "lens-send-user",
       "allowed_topics" => ["lab/test/+/set"]
     }}
  end
end
