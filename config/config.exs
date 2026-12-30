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
  # The request limits of the public endpoint (features/web-security.md). The
  # other config files add keys to `http`, and these stay.
  http: [
    # One message in fragments has at most the size of one frame (64 KiB). The
    # default of Bandit is 8 MB for each socket. Phoenix does not accept this
    # option in the `websocket` options of a socket.
    websocket_options: [max_fragmented_message_size: 65_536],
    # At most 2 x 400 = 800 connections in total. ThousandIsland counts for each
    # acceptor, so one acceptor (400) has room for all 200 LiveView sockets and
    # for HTTP requests. Memory: a socket that holds one message and one frame at
    # the limits uses about 260 KB, so 800 use about 210 MB. With the VM and two
    # times the byte budget of the store (512 MiB) this is below the memory limit
    # of 1 GiB. The ops endpoint (port 9090) is a different server.
    thousand_island_options: [num_acceptors: 2, num_connections: 400]
  ],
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
  "_csrf_token",
  "payload",
  "draft"
]

# The clock skew for the exp and nbf checks of oidcc: 60 s
# (features/oidc-login.md "Login flow" step 2).
config :oidcc, max_clock_skew: 60

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
