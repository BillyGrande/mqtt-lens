import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :mqtt_lens, MqttLensWeb.Endpoint,
  # The app base URL (ml-afc.10). MqttLens.Config.Oidc makes the redirect URI of the Keycloak
  # tests from it: http://localhost:4000/auth/callback. Nothing listens on this port.
  url: [scheme: "http", host: "localhost", port: 4000],
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "KcuttQOYn3fTkBNXzIaFHnhWXpJTSjjwzaanSmtYGmnGM2DmoY7s7NOJ9fZXv8gc",
  server: false,
  # Fixed salts for tests only. Prod reads them from secret files.
  session_signing_salt: "test-session-signing-salt",
  session_encryption_salt: "test-session-encryption-salt",
  live_view: [signing_salt: "test-live-view-signing-salt"]

config :mqtt_lens, MqttLensWeb.OpsEndpoint,
  http: [ip: {127, 0, 0, 1}, port: 9090],
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# The application starts the ingest supervisor with Store and Dispatcher, but no Broker
# (no broker in the unit tests). The integration tests start the Broker with their own env.
config :mqtt_lens, :start_broker, false

# The same for the send connection (MqttLens.Publisher). Some tests start the application with
# publish.enabled = true and the host of an example: this value keeps them off the network. The
# tests of the send connection set it to true and use a server on 127.0.0.1.
config :mqtt_lens, :start_publisher, false

# Only a test build can go past the stop of sending (features/publish.md, P2.7).
# MqttLens.Config.Publish reads this value at compile time. No other config file sets it:
# test/mqtt_lens/config_publish_stop_test.exs checks this.
config :mqtt_lens, :publish_past_stop, true
