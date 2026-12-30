---
type: feature
title: Broker ingest
description: Broker-neutral MQTT connection, the subscribe-only broker user, and subscriptions.
status: draft
tags: [mqtt, broker]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §7.1-7.2
x-mqttlens-beads: [ml-6rc.1, ml-mna.1, ml-mna.7, ml-mna.7.2, ml-mna.7.3, ml-mna.7.4, ml-mna.7.5, ml-mna.7.7, ml-mna.7.8, ml-mna.7.9, ml-mna.7.10, ml-mna.7.11, ml-mna.8, ml-mna.2, ml-mna.10, ml-mna.6, ml-mna.5.2, ml-y05.33, ml-40j.8, ml-40j.10, ml-40j.13, ml-y05.35.3.3, ml-40j.16, ml-y05.35.3.4, ml-40j.17, ml-40j.19, ml-orl, ml-orl.1, ml-orl.6, ml-orl.5, ml-orl.17]
---

# Broker requirements

The app works with each MQTT broker that meets these requirements. The app has no
broker-specific code. EMQX is the reference and test broker
([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).

- The broker supports MQTT 3.1.1 or MQTT 5.0. The app uses only standard MQTT: CONNECT with
  username and password, SUBSCRIBE, retained messages, PUBLISH from the broker to the app.
  With `anonymous = true` the CONNECT has no username and no password (see "Anonymous broker
  access (opt-in)").
- The broker can give one user a permission to subscribe and no permission to publish
  (see "Subscribe-only broker user"). Exception: with `anonymous = true` the app has no broker
  user, and this requirement does not apply (see "Anonymous broker access (opt-in)" and
  [decision 0014](/decisions/0014-anonymous-broker-opt-in.md)).
- The app does not use the broker's HTTP API or admin API.
- The app does not need `$SYS` content. If `$SYS/#` is subscribed, the app shows these topics
  as normal topics. It does not read or parse their payloads.
- The app does not use broker extensions (for example shared subscriptions or broker-specific
  topic prefixes).

# Broker connection (T19)

- One `emqtt` client under the supervisor. Client ID from `client_id` (default `mqtt-lens-<host name>`, see "Configuration"). Clean session
  (MQTT 3.1.1) or clean start (MQTT 5.0).
- `protocol_version` in the config is a string: `"5.0"` (default) or `"3.1.1"`. Any other
  value (also the integer `5`) stops startup (fail closed).
- The broker has authentication on for this user. We recommend a dedicated listener. The one
  exception is `anonymous = true` (see "Anonymous broker access (opt-in)").
- TLS to the broker is optional inside the cluster. It is required for a broker outside the
  cluster, with `verify: :verify_peer` and hostname checks.
- The password is read from a file (a mounted Kubernetes Secret). It is not in an env var or a log.
  With `anonymous = true` there is no password, and the connect options that the `Broker` gives
  to the client have no `username` key and no `password` key.
- Reconnect with exponential backoff and full jitter (1 s → 60 s). The retry count goes back
  to 0 only after the connection stayed up, with a successful subscribe, for 60 s without a
  break (as built, ml-y05.33, PR #135). A connect and a subscribe that succeed do not reset it.
  Thus a connection that fails soon after them does not make a fast reconnect loop. The
  60 s time is a constant in `MqttLens.Broker`, not a config key. The supervisor restarts the
  client on a crash.
- Log events `broker_connected` and `broker_disconnected`. `broker_disconnected` logs only a
  reduced reason (T17): one atom from a fixed list in the code (`:normal`, `:closed`,
  `:timeout`, `:econnrefused`, `:nxdomain`, `:tls_error`, `:frame_too_large`,
  `:frame_parse_error`, `:not_authorized`, `:subscribe_denied`, `:other`) and, if the broker
  sent one, the MQTT reason code (an integer). It never logs the full exit term of the client,
  because that term can contain packet bytes. No password.
- No Will message (T19). The CONNECT packet has no Will message: the connect options that the
  `Broker` gives to the client have no key that starts with `will_` (emqtt options
  `will_topic`, `will_payload`, `will_retain`, `will_qos`, `will_props`). A Will message makes
  the broker publish for the app user, and the app never makes the broker publish.
- Maximum packet size (T6), for both protocol versions: the adapter puts
  `:"Maximum-Packet-Size" => max_packet_bytes` (an atom key) into the emqtt `properties` option. emqtt uses
  this value as the `max_size` of its frame parser (`emqtt.erl` `init_parse_state/1`, emqtt
  1.16.2). emqtt compares this value with the remaining length of each frame (the frame
  without its fixed header of 2 to 5 bytes). Without it the parser limit is 268 435 455 bytes.
  - MQTT 5.0: emqtt also sends the value as the CONNECT property Maximum Packet Size, so the
    broker does not send a bigger packet.
  - MQTT 3.1.1: emqtt does not send properties, but its parser still uses the value. A frame
    above `max_packet_bytes` gives the error `frame_too_large`; emqtt closes the connection and
    the `Broker` reconnects with backoff (see concern 6).
  The rules and the numbers are in [resource safety](/architecture/resource-safety.md),
  "Ingest byte bound".
- emqtt log events can contain packet bytes (for example `frame_parse_error` has the key
  `data` with the received bytes). The app reduces each log event from an emqtt module before
  a handler writes it ([observability](/architecture/observability.md), "Crash reports and
  library log events").
- The topic validation module is `MqttLens.Authz.Topic` (it exists). The ingest code uses it
  and does not add a second topic module.

## Subscribe-only broker user (broker-neutral rule)

**The broker user of mqtt-lens can subscribe, and it cannot publish.** This is a rule for
every broker, not only for EMQX. The one exception is the opt-in `anonymous = true`: then the
app has no broker user, and this rule does not apply (see "Anonymous broker access (opt-in)"
and [decision 0014](/decisions/0014-anonymous-broker-opt-in.md)).

- The broker denies publish to `#` for this user.
- The broker allows subscribe only to the configured `subscribe_roots`.
- If the app has a bug, the broker still blocks publish (defense in depth, T19).
- The deployment configures this in the broker. The repository gives examples only.

Examples (not requirements):

- EMQX (reference): an authorization rule for the user: deny `publish` on `#`, allow
  `subscribe` on each root.
- Mosquitto: an `acl_file` entry for the user with `topic read <root>` for each root and no
  `write` or `readwrite` entry.

The planned send function does not change this rule. The read connection stays subscribe-only,
and its client gets no send function. Sending uses a second connection
([publish](/features/publish.md), section 3). This connection is built (ml-orl.5), and only
`MqttLens.Publish` uses it (ml-orl.7). No page calls `MqttLens.Publish` yet, and a release does not start with `publish.enabled = true`:

- Recommended (option B): a second broker user with a narrow publish ACL. It needs `tls = true`.
- Option A: a second anonymous connection, only for a broker with `anonymous = true` and only
  with its own opt-in ([decision 0016](/decisions/0016-publish-opt-in.md)).

# Configuration (`[broker]` table)

The `[broker]` table of `mqtt-lens.toml` is required. An unknown key, a wrong type or a value
out of range stops startup (fail closed).

| Key | Type | Default | Rule |
|---|---|---|---|
| `host` | string | (required) | A host name or an IPv4 address (same pattern as `public_host`). |
| `port` | integer | `1883`, or `8883` if `tls = true` | 1 to 65535. |
| `tls` | boolean | `false` | `true`: TLS 1.2 or 1.3, `verify: :verify_peer`, SNI and hostname check against `host`. Ciphers are explicit (as built, ml-mna.5.2, PR #94): the OTP default suites for TLS 1.3 and TLS 1.2 (`:ssl.cipher_suites(:default, version)`). No RC4, DES or 3DES suite is offered. These TLS options are in `MqttLens.Broker.Connection`, one source for the read connection and the send connection (as built, ml-orl.5). |
| `ca_file` | string | (none) | Only with `tls = true`. A PEM file with the CA certificates. If it is not set, the app uses the system CA store (`:public_key.cacerts_get/0`). `ca_file` with `tls = false` stops startup. |
| `anonymous` | boolean | `false` | `true`: the app connects with no username and no password. With `true`, `username` must not be set, and an entry with the name `mqtt_password` (a file, a directory or a symlink, also a broken symlink) must not exist in the secrets directory; either one stops startup (see "The `mqtt_password` entry"). A value that is not a boolean stops startup. See "Anonymous broker access (opt-in)". |
| `username` | string | (required if `anonymous = false`) | 1 to 256 bytes, valid UTF-8, no control characters. Must not be set if `anonymous = true`. |
| `protocol_version` | string | `"5.0"` | `"5.0"` or `"3.1.1"` (see "Broker connection"). |
| `client_id` | string | see below | 1 to 64 bytes, only `A-Z a-z 0-9 _ -`. |
| `subscribe_roots` | array of strings | `["#"]` | 1 to 32 entries. Each entry passes `MqttLens.Authz.Topic.validate_filter/1`. No duplicates. |

- The MQTT password is the secret file `mqtt_password` in the secrets directory. With
  `anonymous = false` (the default) it has the same rules as the other secret files: required,
  not empty after `String.trim/1`, never in a log or an `inspect/1` output. With
  `anonymous = true` an entry with the name `mqtt_password` must not exist in the secrets
  directory. See "The `mqtt_password` entry" below.
- Default `client_id`: `mqtt-lens-` and the host name. The host name comes from the env var
  `HOSTNAME` (Kubernetes sets it to the pod name), else from `:inet.gethostname/0`. Each
  character outside `A-Z a-z 0-9 _ -` becomes `-` (a byte that is not valid UTF-8 counts as
  one character). The result is cut to 64 bytes.
- The broker config is validated in a module of its own (`MqttLens.Config.Broker`), not in
  `MqttLens.Config.load!/2`. `MqttLens.Config` only accepts `broker` and `limits` as known top
  keys. The existing config tests change only in their test data: the tests that run prod
  `config/runtime.exs` get a valid `[broker]` table and the `mqtt_password` file (ml-mna.2).

## As built (ml-mna.2, PR #63)

`MqttLens.Config.Broker` (`lib/mqtt_lens/config/broker.ex`) is built. `MqttLens.Config` accepts
`broker` and `limits` as known top keys; `config/runtime.exs` (prod only) calls
`MqttLens.Config.Broker.load!/2` and puts the result in the app env key `:broker`.

- `load!(settings, secrets_dir)` returns a plain map with the atom keys `host`, `port`, `tls`,
  `ca_file`, `anonymous`, `username`, `password`, `protocol_version` (a string), `client_id`
  and `subscribe_roots`. It is not a struct. The defaults are as in the table above.
- `password` is a 0-arity function that returns the trimmed file text, so `inspect/1` and the
  Erlang `~p` show only a function. It is `nil` with `anonymous = true`, and `username` is
  then `nil` too. The function is in the app env, so the release reboot concern is open
  (ml-mna.2.1).
- The module reports all errors of the `[broker]` table in one `MqttLens.Config.Error`
  message. Each error names the table (`broker`, `settings`), the key (`broker.<key>`) or the file (`mqtt_password`). No message
  has the content of the password file. An unknown key is reported as a string, with no atom.
- The `[broker]` table is required: a missing table, or a table that is not a table, stops
  startup. A non-map `settings` argument also gives `Config.Error`.
- `anonymous`: a non-boolean value stops startup. With `anonymous = true` the `username` key
  and an `mqtt_password` entry stop startup. The entry check uses `File.lstat/1` only and does
  not read the content.
- `anonymous` absent or `false`: `username` is required (1 to 256 bytes, valid UTF-8, no
  control characters). `mqtt_password` is read with `MqttLens.Config.Files.read/1`. A missing,
  empty or whitespace-only file stops startup, and so does a directory, a broken symlink or a
  file that the app cannot read. A symlink to a readable regular file loads.
- `host` must match a host name or IPv4 pattern. `ca_file` needs `tls = true`. `subscribe_roots`
  entries pass `MqttLens.Authz.Topic.validate_filter/1`.
- `log_startup_warning/1` logs one `Logger.warning` with the fixed text that starts with
  `INSECURE:` and names T19, and the metadata `event: :broker_anonymous`, only if `anonymous`
  is `true`. `load!/2` logs nothing. A `credo:disable-for-next-line` for
  `MissedMetadataKeyInLoggerConfig` sits on this call; the proper fix is `:event` in the
  default formatter metadata of `config/config.exs` (ml-mna.2.2).

File reads (ml-mna.10): `MqttLens.Config.Files` reads only a regular file, or a symlink to
one, of at most 1 MiB. The type check comes before the open, so a FIFO or a device does not
block the start. This applies to `mqtt_password` and `ca_file`.

The app reads `ca_file` only at connect time. A missing file, a wrong type, a size above 1 MiB
or a file with no certificate does not stop the start: the connect fails with the reason
`tls_error`. Open: must the start check the file (ml-mna.10.1)?

## Anonymous broker access (opt-in)

Some brokers allow a connection with no username and no password. The app supports this only
with an explicit opt-in: `anonymous = true` in the `[broker]` table.

- Default `anonymous = false`: `username` and `mqtt_password` are required (fail closed). A
  missing `username` or a missing or invalid `mqtt_password` entry (see "The `mqtt_password`
  entry" below) stops startup.
- `anonymous = true`: `username` must not be in the `[broker]` table, and an entry with the
  name `mqtt_password` must not exist in the secrets directory. If one of them is set, startup
  stops with a `MqttLens.Config.Error` that names the key or the file. The error text never
  contains the content of the file.
- `anonymous = true` with no `username` and no `mqtt_password`: the config loads. The CONNECT
  packet has no username and no password.
- The `mqtt_password` entry. The check uses `File.lstat/1` on the path
  `<secrets directory>/mqtt_password`. It does not read the content of the entry.
  - "Exists" means: `File.lstat/1` does not return `{:error, :enoent}`. A regular file, a
    directory, a symlink (also a broken symlink) and a file that the app cannot read all
    exist.
  - `anonymous = true`: an entry that exists stops startup (also an empty file). Any
    `File.lstat/1` error other than `:enoent` also stops startup (fail closed).
  - `anonymous = false`: the entry must be a readable regular file of at most 1 MiB, or a
    symlink to one. A larger file, a FIFO, a device, a
    missing entry, a directory, a broken symlink or a file that the app cannot read stops
    startup.
- `anonymous` with a value that is not a boolean (for example `"true"` or `1`) stops startup.
- Startup warning: with `anonymous = true` the app logs one warning at level `:warning`.
  - The app logs it one time for each start of the application. It does not log it for each
    reconnect or for each `Broker` restart.
  - The log event name is `broker_anonymous`. It is in the log metadata, key `event`. The
    text does not have to contain it.
  - The text starts with `INSECURE:`. It says that the app connects to the broker with no
    authentication. It also says that the subscribe-only broker user control (T19) is off.
  - The text and the log metadata contain no secret, no host name, no username, no
    `client_id` and no topic. The text is fixed: it contains no config value. The only
    metadata key that the app adds is `event`. Thus the log entry has only the level, the
    `event` metadata and the fixed text (and the metadata that the logger adds to each entry,
    for example the time).
- The warning comes from `MqttLens.Config.Broker.log_startup_warning/1`. It takes the broker
  config and logs the warning only if `anonymous` is `true`. The application start calls it one
  time, before the ingest supervisor starts (as built, ml-mna.6).
- Effect on T19: the app has no broker user of its own. The broker cannot give a
  subscribe-only rule to the app only, so the rule "Subscribe-only broker user" does not apply.
  Each anonymous client of the broker has the same rights as the app. The "No Will message"
  rule does not change. See concern 8.
- Partial T19 control (recommendation): the deployment denies publish for all anonymous
  clients on the broker, if the broker can do this. Examples (not requirements): in Mosquitto,
  `topic read <root>` lines in the `acl_file` before the first `user` line apply to anonymous
  clients; in EMQX, an authorization rule for anonymous clients denies `publish` on `#`. This
  control does not stop a client ID takeover. We also recommend that the broker denies
  subscribe to `$SYS/#` for all anonymous clients (see "Client ID takeover").
- Client ID takeover (availability): each client that reaches the broker can connect with the
  `client_id` of the app. The broker then disconnects the app (session takeover). An attacker
  (A3) can keep the ingest down with a reconnect loop. With a broker user, the broker ACL can
  bind the `client_id` to the user. With `anonymous = true` it cannot. The default `client_id`
  (`mqtt-lens-` and the pod name) is easy to guess. We recommend that a deployment with
  `anonymous = true` sets `client_id` to a value that is not easy to guess.
  - Limit of this control: the `client_id` is not a secret. It is in `mqtt-lens.toml`, and
    this file is in a ConfigMap ([deployment](/architecture/deployment.md)).
  - Limit of this control: some brokers publish client connect events that contain the client
    ID (for example EMQX, on `$SYS/brokers/<node>/clients/<clientid>/connected`). With
    `anonymous = true` each anonymous client can subscribe. A client that subscribes to
    `$SYS/#` can learn the `client_id` of the app at each reconnect.
  - Thus a `client_id` that is not easy to guess helps only if the broker does not show client
    IDs to anonymous clients. We recommend that the broker denies subscribe to `$SYS/#` for
    all anonymous clients, together with the deny-publish recommendation above. Even then, the
    control is weak. It does not stop a client that knows the `client_id` from the config.
- `anonymous = true` does not permit sending. The planned send function needs its own settings
  ([publish](/features/publish.md), section 2). If a deployment uses option A of
  [decision 0016](/decisions/0016-publish-opt-in.md), it cannot follow the recommendation to
  deny publish for all anonymous clients on the allowed topics. It keeps the deny rule for all
  other topics, if the broker can do this.
- Shipped examples: no default config and no file that runs as it is sets `anonymous = true`.
  One documentation example shows it: the chart README (`deploy/helm/mqtt-lens/README.md`),
  with a risk text and `tls = true` (as built, ml-40j.8, PR #138). Each other file that sets
  it must be clearly for local test only (its name or its first comment line says so). The
  test fixtures in `test/support/image` keep `anonymous = false`. See
  [decision 0014](/decisions/0014-anonymous-broker-opt-in.md), point 6.
- Use: test and development, and a broker that is only reachable from the cluster network. A
  production deployment that uses it accepts the risk in writing (concern 1).

# Subscriptions

- `subscribe_roots` in the config (default `["#"]`), QoS 0.
- `$SYS/#` only if the config asks for it: an entry `"$SYS/#"` in `subscribe_roots`. The `#`
  root does not get `$SYS` topics (MQTT rule). Do not set `"$SYS/#"` in `subscribe_roots`
  together with `anonymous = true`: the app is then an anonymous client too, so the
  recommended deny rule for `$SYS/#` (see "Client ID takeover") also refuses this root.
- At startup, retained messages arrive with the subscription and fill the tree.
- After each reconnect the app subscribes again (clean session). Retained messages arrive again.
  The store keeps its data over a reconnect.
- If the broker refuses one root (SUBACK reason code 0x80 or higher), the app logs
  `broker_subscribe_denied` with the root (a config value) and keeps the other roots. If the
  broker refuses all roots, the app disconnects and reconnects with backoff.
- EMQX can refuse the default root `#`. Its standard access rules (`acl.conf`) refuse the
  filters `#`, `+/#` and `$SYS/#` for all clients that are not on localhost. For such a broker,
  the operator sets `subscribe_roots` to the top-level topics that the app must show and that
  the access rules permit, for example `["site/#", "lab/#"]`. The app does not show a topic that
  is not below one of these entries. The chart README says this and what the operator sees
  (ml-40j.13, PR #147).
- The readiness check does not include the broker connection. The topics page shows a notice
  when the broker refused all roots, and an other notice when it refused only a part of them
  ([routes](/features/routes.md), "Notices").
- `Broker.partly_refused?/0` (as built, ml-y05.35.3.4, PR #155) is `true` only when the
  connection is up and, at its last subscribe, the broker accepted one root or more and refused
  one or more. In all other states, also with no `Broker` process, it is `false`. It never waits
  for the `Broker`. It has no message of its own: it changes only together with the state.
- `Broker.status/0` and `Broker.subscribe_status/0` give the connection state
  ([supervision tree](/architecture/supervision-tree.md), "Metrics tables and broker state").

# Ingest checks

`MqttLens.Broker` does these checks for each PUBLISH, before the store sees it. A message that
fails a check is dropped and counted (telemetry, see
[resource safety](/architecture/resource-safety.md)). No check makes an atom from the data.

1. Mailbox: if the `Broker` message queue is longer than `ingest_queue_max`, the `Broker`
   drops PUBLISH messages (reason `:queue_full`) until the queue is shorter than half of the
   limit. It does not call the store for a dropped message. The memory bound of the mailbox in
   bytes is `ingest_queue_max × max_packet_bytes` ([resource safety](/architecture/resource-safety.md),
   "Ingest byte bound").
2. Topic length: more than `max_topic_bytes` gives reason `:topic_too_long`.
3. Topic form: a topic that fails `MqttLens.Authz.Topic.validate_topic/1` (for example not UTF-8, NUL, a
   wildcard character, empty) gives reason `:topic_invalid`.
4. The `Broker` then calls `Store.put/1` and, if the store keeps the message,
   `Dispatcher.push/2` ([supervision tree](/architecture/supervision-tree.md)). `push/2` copies
   the topic, so a batch item never refers to the received packet (supervision tree,
   "Dispatcher"). If the call times out or the `Store` is not running, the `Broker` drops the
   message (reason `:store_timeout` or `:store_down`) and does not crash (supervision tree,
   "Timeout and restart behavior"). The `Broker` never logs or raises again the exit term of
   `put/1`, because it contains the message.

The app keeps the topic, the payload, the retain flag and the QoS. It does not keep MQTT 5
properties (user properties, content type, response topic). A retained message with an empty
payload is stored as a message with an empty payload.

No topic name and no payload goes into a log. This includes crash reports of `Broker`,
`Store` and `Dispatcher` (`format_status/1`, [supervision tree](/architecture/supervision-tree.md),
"Crash reports") and emqtt log events ([observability](/architecture/observability.md)).

# Reference setup: EMQX

EMQX 6.2.2 is the reference and test broker ([decision 0011](/decisions/0011-reference-broker-emqx.md)).
`make integration` runs it in Docker with a user that has the subscribe-only ACL above.

# Concerns and open questions

1. **Broker without per-user publish deny.** If a broker cannot deny publish for one user, the
   T19 control is gone. The same is true for `anonymous = true`. The app cannot check the ACL,
   because it never publishes. The deployment owner must accept this risk in writing. The
   `INSECURE:` startup warning shows the anonymous case in the log. Open: does the beta README
   say this?
2. **Client certificate authentication.** In scope are username and password, and anonymous
   access (`anonymous = true`). Open: is MQTT client certificate (mTLS) authentication
   necessary after the beta?
3. **MQTT 3.1.1 not tested.** CI tests only the reference broker. Proposal (ml-mna.1): the M5
   integration task connects one time with `protocol_version = "3.1.1"` against the reference
   broker. Owner confirms.
4. **Client ID length.** MQTT 3.1.1 says that a broker must accept client IDs of 1 to 23
   bytes. It can refuse longer IDs. The default `client_id` can be longer than 23 bytes.
   Proposal: keep 64 bytes; a deployment with a strict broker sets `client_id`. Owner confirms.
5. **Two replicas.** Two pods with the same `client_id` disconnect each other. The deployment
   has one replica ([deployment](/architecture/deployment.md)), and the default `client_id`
   contains the pod name.
6. **Oversize packet with MQTT 3.1.1.** The emqtt parser limit is `max_packet_bytes` (see
   "Broker connection"). A packet above it gives `frame_too_large` and a disconnect. The
   message is lost, and the messages in the same TCP read can be lost too. One big retained
   message can cause a reconnect loop, because the broker sends it again after each subscribe.
   Such a connection does not stay up for 60 s, so the retry count grows and the backoff goes
   up to 60 s. Proposal: the README tells MQTT 3.1.1 users to set the broker
   listener max packet size to `max_packet_bytes` or lower, so the broker drops the big message
   and the connection stays up. Owner confirms.
7. **emqtt log filter.** The log filter for emqtt events ([observability](/architecture/observability.md))
   removes the details of emqtt errors (for example the reason of a socket error). This makes
   debugging of connection problems harder. The `Broker` still logs `broker_disconnected` with
   the reduced reason. Proposal: accept for the beta; keep the filter in all envs, also `:dev`,
   so the tests see the same behavior. Owner confirms.
8. **Anonymous access (owner decision 2026-12-08, ml-mna.7,
   [decision 0014](/decisions/0014-anonymous-broker-opt-in.md)).** `anonymous = true` removes the
   subscribe-only control (T19), because there is no broker user of the app. It also lets each
   client that reaches the broker take over the `client_id` of the app (availability). Controls:
   default `false`, the exclusive rule with `username` and `mqtt_password` (a mix of both modes
   stops startup), the `INSECURE:` warning at each startup, and no default config with
   `anonymous = true` (the one documentation example has a risk text). Recommended: the broker denies publish and denies subscribe to `$SYS/#`
   for all anonymous clients, and the deployment sets a `client_id` that is not easy to guess.
   The `client_id` is not a secret, so this is a weak control (see "Client ID takeover"). Open:
   does the BETA notice or the README name `anonymous = true` as unsafe for production?
   Closed (ml-mna.7.10): the log event `broker_anonymous` is in
   [observability](/architecture/observability.md) (PR #61).

# Citations

1. [Resource safety](/architecture/resource-safety.md)
2. [emqtt without QUIC](/decisions/0004-emqtt-without-quic.md)
3. [Reference broker EMQX](/decisions/0011-reference-broker-emqx.md)
4. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
5. [Supervision tree](/architecture/supervision-tree.md)
6. [Authorization](/features/authorization.md)
7. [Anonymous broker access as an explicit opt-in](/decisions/0014-anonymous-broker-opt-in.md)
8. [Send payloads (publish)](/features/publish.md)
