# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :mqtt_lens,
  generators: [timestamp_type: :utc_datetime]

# Configure the endpoint
config :mqtt_lens, MqttLensWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: MqttLensWeb.ErrorHTML, json: MqttLensWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: MqttLens.PubSub

# The ops endpoint: /healthz, /readyz and /metrics. No HTML.
config :mqtt_lens, MqttLensWeb.OpsEndpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [port: 9090]

# Origin of the Keycloak server, used in the CSP form-action directive.
# config/runtime.exs sets it from oidc.issuer in prod. The signing and
# encryption salts are not set here: they come from secret files in prod.
config :mqtt_lens, :oidc_origin, "https://keycloak.localhost"

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  mqtt_lens: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.3",
  mqtt_lens: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Parameters that Phoenix never logs (architecture/observability.md). Phoenix
# filters each key that contains one of these strings.
config :phoenix, :filter_parameters, [
  "code",
  "state",
  "nonce",
  "token",
  "id_token",
  "access_token",
  "refresh_token",
  "password",
  "secret",
  "client_secret",
  "_csrf_token"
]

# The clock skew for the exp and nbf checks of oidcc: 60 s
# (features/oidc-login.md "Login flow" step 2).
config :oidcc, max_clock_skew: 60

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
