---
type: feature
title: Send payloads (publish)
description: PLANNED, a user cannot send yet; the role permission, the [publish] table with its startup checks, the session values, the send connection, the audit writer and the one send function with its limits are built, the page is not. Rules for sending a payload to an MQTT topic - opt-in, role permission, second connection, confirmation, limits, audit and loss of access.
status: approved
tags: [mqtt, publish, authz, security]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
verified:
  - by: human:BillyGrande
    at: 2026-12-29T08:03:17Z
x-mqttlens-beads: [ml-orl, ml-orl.1, ml-orl.14, ml-orl.2, ml-orl.4, ml-orl.15, ml-orl.3, ml-orl.16, ml-orl.6, ml-orl.5, ml-orl.17, ml-orl.7, ml-orl.18]
---

# Send payloads (publish)

**Status: planned. The app cannot send a message now.** A release does not start with
`publish.enabled = true` (P2.7). Some parts are built, and **no page calls `MqttLens.Publish`
yet**:

- the role permission (section 1, ml-orl.2, PR #192),
- the `[publish]` table with its startup checks and the stop (section 2, ml-orl.3, PR #195),
- the send connection (section 3, ml-orl.5, PR #198),
- the audit writer (section 6, ml-orl.4, PR #193),
- the permission to send, `session_ref` and the send window of a session (sections 1, 6 and 7,
  ml-orl.6, PR #197),
- the one send function with its checks and limits, which calls the send connection and the
  audit writer (sections 4 to 6, ml-orl.7, PR #200).

Not built: the page of sending, thus the three events of section 4, the send form and the texts
of section 8 (ml-orl.8).

The notes "as built" in these sections describe them. On 2026-12-29 the owner approved this
spec, [decision 0016](/decisions/0016-publish-opt-in.md), the "Publish" section of the
[threat model](/architecture/threat-model.md) and the start of the build tasks. The text below
uses the present tense for the planned behaviour.

## Summary

- The default is no sending. The operator must turn it on in two or three places: the
  `[publish]` table, a role with a `publish` list and, for an anonymous broker, one more key.
- A user can send only to a topic that a role of the user permits **and** that the deployment
  permits.
- Each send has two steps: prepare and confirm. The app sends a message at most one time. It
  starts no send after the deadline. The network or the broker can still deliver a message late
  (P3.13).
- Each send and each refusal is in the audit log. If the app cannot write the audit line, it
  does not send.
- The read connection stays subscribe-only. `allow` and `deny` keep their meaning.

# 1. Role permission

A role gets the optional key `publish`: a list of topic filters, default `[]`.

```toml
[[roles]]
name    = "lab-tester"
groups  = ["/mqtt-lens/lab-testers"]
allow   = ["lab/test/#"]
deny    = []
publish = ["lab/test/+/set"]
```

- P1.1 A role applies to groups of the OIDC provider, not to user names. To let one user send,
  the administrator of the provider puts the user in a group that only the senders have.
- P1.2 A `publish` filter obeys `Topic.validate_filter/1` and these rules. A filter that breaks
  one of them stops the start.
  - It has no `#`.
  - `+` is permitted, but not as the first level.
  - The first level does not start with `$`.
  - A role has at most 32 `publish` filters.

  A later version can permit more with no breaking change. It cannot permit less. Thus the
  first version is strict.
- P1.3 A user can send to a topic only when a `publish` filter of an applied role matches the
  topic **and** no `deny` filter of an applied role matches it. There is no `deny_publish` key:
  to permit less, write a narrower `publish` list.
- P1.4 `publish` gives no read access. `allow` gives no permission to send. A user can have the
  permission to send to a topic that the user cannot read.
- P1.5 The permission is a separate compiled value, `MqttLens.Authz.PublishScope`. It is never
  a part of the read `Scope`, and no function takes one in place of the other. It is a sealed
  closure, and each hand-made value permits nothing. The module `MqttLens.Authz.PublishScope`
  makes the closure, and its check accepts only a closure of this module. The check of the
  `Scope` accepts only a closure of `MqttLens.Authz`. Thus a `Scope` with a publish closure
  shows nothing, and a `PublishScope` with a read closure permits nothing. A test shows both.
- P1.6 If a role in the list is invalid, no user gets a permission to send (fail closed).
- P1.7 The permission is compiled at login and is in the server-side session. The view filter
  of the page has no effect on it.

## Role permission (as built)

ml-orl.2, PR #192. Details of the modules are in
[authorization](/features/authorization.md), "Model and Scope (as built)".

- `Role.new/1` and `Role.check/1` check the `publish` list with the rules of P1.2
  (`Topic.validate_publish_filter/1`).
- `MqttLens.Authz.PublishScope.compile(roles, user_groups)` always returns a `%PublishScope{}`.
  `PublishScope.permits?(publish_scope, topic)` returns a boolean and does not raise (P1.3,
  P1.5, P1.6).
- P1.7 (as built, ml-orl.6, PR #197): with `enabled = true`, `AuthController` calls
  `PublishScope.compile/2` at login with the groups that give the roles (with
  `groups_source = "userinfo"` the groups of the userinfo response), and `Auth.Sessions` keeps
  the result in the session. With sending off the lists are not compiled, and the session has a
  `PublishScope` that permits nothing. The same is true for a session that gets a value of a
  different type. Check 7 of section 4 calls `permits?/2`; no page
  calls this check yet.
- No function tells if a `PublishScope` permits any topic. The form of P4.14 needs this
  (ml-orl.8).
- The configuration checks the `publish` lists with the rules of P2.1 and P2.2: "Opt-in and
  startup checks (as built)" (ml-orl.3).

# 2. Opt-in and startup checks

The `[publish]` table of `mqtt-lens.toml` is optional. An unknown key, a wrong type or a value
out of range stops the start, also with `enabled = false`.

| Key | Type | Default | Rule |
|---|---|---|---|
| `enabled` | boolean | `false` | Only `true` turns sending on. |
| `anonymous` | boolean | `false` | `true`: the send connection has no username and no password (option A). This key is separate from `broker.anonymous`. |
| `username` | string | required if `anonymous = false` | The second broker user (option B). Same rules as `broker.username`. |
| `client_id` | string | client ID of the read connection, cut to 60 bytes, and `-pub` | Same rules as `broker.client_id`. |
| `allowed_topics` | array of strings | required if `enabled = true` | The topics that the deployment permits for all users. 1 to 32 filters with the rules of P1.2. With `anonymous = true`: 1 to 16 exact topic names, with no wildcard. |
| `send_window_minutes` | integer | `15` | 1 to 60 (section 7). |
| `require_fresh_login` | boolean | `false` | `true`: the send window needs a real new login at the provider (P7.8). |
| `max_payload_bytes` | integer | `4096` | 1 to 16384 (section 5). |
| `user_events_per_minute` | integer | `20` | 2 to 120 (section 5). |
| `total_sends_per_minute` | integer | `30` | 1 to 600 (section 5). |

The password of the second broker user is the secret file `mqtt_publish_password`. It has the
rules of the `mqtt_password` entry ([broker ingest](/features/broker-ingest.md)).

- P2.1 With no `[publish]` table, a role with a `publish` list that is not empty stops the
  start. Thus an operator cannot think that sending works.
- P2.2 With an explicit `enabled = false`, the app starts, also when roles have a `publish`
  list. Sending is off, no user has a permission to send, and the send connection does not
  start. This is the fast way to turn sending off.
- P2.3 With `enabled = true`, each of these combinations stops the start:
  1. No role has a `publish` list that is not empty.
  2. `publish.anonymous = true` and `broker.anonymous = false`.
  3. `publish.anonymous = true`, and `publish.username` or an entry `mqtt_publish_password`
     exists.
  4. `publish.anonymous = false`, and `publish.username` or a valid `mqtt_publish_password` is
     missing.
  5. `publish.username` is equal to `broker.username`.
  6. The two connections have the same client ID.
  7. `allowed_topics` is missing, empty or not valid for the mode.
  8. `oidc.insecure_http_issuer = true`.
  9. `publish.anonymous = false` and `broker.tls = false`. Without TLS, a person on the network
     path can read the password of the second broker user and send with no check of the app.
- P2.4 `broker.anonymous = true` alone never permits sending. `broker.anonymous = true` with a
  second broker user (`publish.anonymous = false`) is a valid combination, and it is better
  than option A.
- P2.5 With `enabled = true` and `anonymous = true`, the app logs one `INSECURE:` warning at each
  start (event `publish_anonymous`, [observability](/architecture/observability.md)). With
  `broker.tls = false` the app starts, because option A has no password to protect. The warning
  then also says that the connection is not encrypted and that a person on the network path can
  read and change the messages.
- P2.6 No default config and no example file that runs as it is sets `publish.enabled = true`.
- P2.7 During the implementation, the code has a stop: `publish.enabled = true` stops each
  start, and no setting or environment variable changes this. Only a test build can go past the
  stop, with a value that is fixed at compile time. A check of the release image shows that the
  image does not start with `publish.enabled = true`. The stop goes away only after the security
  review of the code and the M8 security review pass
  ([threat model](/architecture/threat-model.md), "Checks before sending is on").

## Opt-in and startup checks (as built)

ml-orl.3, PR #195. The `[publish]` table, the checks of P2.1 to P2.3 and the stop of P2.7 are in
the code. The send connection and the send function are built too (ml-orl.5, ml-orl.7), but no
page calls `MqttLens.Publish`, and there is no send event.

- `MqttLens.Config.Publish` (`lib/mqtt_lens/config/publish.ex`) checks the table and the secret
  `mqtt_publish_password`. `MqttLens.Config.Startup` runs it with the other loaders, and
  `config/runtime.exs` puts the result in the app env key `:publish`, also with no table. The
  password is a function, or `nil` when sending is off or the send connection is anonymous.
- The app reads the secret `mqtt_publish_password` only with `enabled = true`.
- The errors have no value of a setting or of a secret.
- A `publish` list that is not empty, with no `[publish]` table, stops the start (P2.1):
  `bad_keys: publish is not available with no [publish] table`. An empty list starts.
- A `[publish]` table with no `enabled` key, and a role with a `publish` list that is not empty,
  stops the start:
  `bad_keys: publish needs an explicit publish.enabled in the [publish] table`. P2.2 permits this
  start only with an explicit `enabled = false`. With no such list the table starts, and sending
  is off.
- Without `enabled = true`, the loaded roles have no `publish` list. Thus they give no
  permission to send (P2.2). The `publish` filters are still checked (P1.2).
- With sending off, an empty `allowed_topics`, or a list that is not valid for the mode (a
  wildcard or more than 16 topics with `anonymous = true`), does not stop the start. These rules
  are for `enabled = true` (P2.3, 7). A filter that breaks P1.2, or more than 32 filters, always
  stops the start.
- The default client ID of the read connection comes from `MqttLens.Config.Broker`. When the
  `[broker]` table is not valid and has no `client_id`, check 6 of P2.3 does not run. The start
  stops for the errors of the broker.
- The stop: `publish.enabled = true` stops each start of a release, with the line
  `publish.enabled = true is not available` and the other errors of the configuration.
- The app env `:publish` has two checks (`Config.Publish.check_start!/1`): in
  `config/runtime.exs`, on the value from before this file sets it, and at the start of the
  application. A release accepts only no value or a value with `enabled: false`. The stop is no
  control against a person who can set flags of the Erlang VM, because this person can run code
  in it.
- Only a test build can go past the stop. The value `:publish_past_stop` is read at compile
  time, and only `config/test.exs` sets it.
- `scripts/ci/image-check.sh` checks that the release image does not start with
  `enabled = true` ([supply chain](/architecture/supply-chain.md), "Check of the release image").
- P2.5: the warning `publish_anonymous` is in the code. A release cannot log it, because it does
  not start with `enabled = true`.

# 3. The send connection

- P3.1 The send connection is a second MQTT connection in its own process
  (`MqttLens.Publisher`) under its own supervisor. A failure of it does not stop the ingest or
  the app.
- P3.2 It starts with the application, only with `enabled = true`. It does not wait for the
  first send.
- P3.3 It uses `host`, `port`, `tls`, `ca_file` and `protocol_version` of `[broker]`. A user
  cannot enter a host.
- P3.4 It has its own client ID and, with option B, its own username and password. With option
  A the connect options have no `username` key and no `password` key.
- P3.5 It has no Will message. It has a clean session or clean start. It never subscribes, and
  it drops each message that it receives.
- P3.6 The client behaviour of the read connection (`MqttLens.Broker.Client`) gets no send
  function. The send connection has its own behaviour. Only one module of the app calls a send
  function of the MQTT library.
- P3.7 It reconnects with the backoff rules of the read connection. The reconnect function of
  the MQTT library stays off, because it can send stored messages again.
- P3.8 When it is not connected, a send is refused at once (`not_connected`). The page shows
  this state in the send form. `/readyz` does not change.
- P3.9 There is no send queue. The connection handles one send at a time:
  - A request has a deadline of 2 s after the confirmation. The process checks the deadline
    immediately before the send. After the deadline it does not send (`expired`).
  - If the MQTT client does not answer in 3 s, the process kills this client. It does not ask
    the client to stop, because a client that hangs in a send does not answer. The result is
    `unknown`.
  - The page waits for at most 6 s. Then the result is `unknown`.
  - After a reconnect the app sends nothing again.
- P3.10 **After the call of the MQTT client starts, each result that is not `ok` is `unknown`**:
  an error, an exit of the client or a timeout. It is never `refused`, because the message is
  possibly on the network. The process catches the exit, does not try again and sends nothing
  again. Only a failure before this call is `refused`.
  If the send process itself stops or gives no answer after the page gave it the request, the page
  cannot know if this call started. Then the result is also `unknown`, not `check_failed`.
- P3.11 The TCP socket of the send connection, also below TLS, has these options, so that old data
  does not stay in it for a long time:
  - A send timeout of 2 s that closes the socket.
  - A TCP user timeout of 5 s: the operating system closes the connection when the other side
    does not confirm data in this time.
  - Linger on with 0 s: when the socket closes, the data that is not sent is removed.
- P3.12 With `protocol_version = "5.0"`, each message has a Message Expiry Interval of 5 s. A
  broker that obeys MQTT 5 then does not give the message to a device that connects later. MQTT
  3.1.1 has no such property, and the app sends none. The expiry argument of the send function of
  the MQTT library is not used: it has no effect with QoS 0.
- P3.13 The rule of the app is: **it starts no send after the deadline.** It is not a promise
  about the delivery. These cases stay possible:
  - The network stops after the send. The operating system can send the data again until the
    timeout of P3.11. A proxy between the app and the broker can keep it longer.
  - The broker keeps the message for a device that is not connected. With MQTT 3.1.1 there is no
    time limit from the app.
  - The connection of the browser is slow. The confirmation can come to the server up to 60 s
    after the draft was made (P4.9). The 2 s start only then.

## Send connection (as built)

ml-orl.5, PR #198. Only `MqttLens.Publish` sends through this connection, and no page calls
`MqttLens.Publish` yet. A release does not start with `enabled = true` (P2.7). Thus no release
starts this process.

Modules: `MqttLens.Publisher` (`lib/mqtt_lens/publisher.ex`), the behaviour
`MqttLens.Publisher.Client` and its `emqtt` adapter `MqttLens.Publisher.Client.Emqtt`
(`lib/mqtt_lens/publisher/client.ex`), and `MqttLens.Broker.Connection`
(`lib/mqtt_lens/broker/connection.ex`), the one source of the TLS options and of the fixed
reason atoms for the two connections.

Interface:

- `Publisher.publish(topic, payload, deadline, opts \\ [])` returns `:sent`, `:unknown` or
  `{:refused, reason}` with `:not_connected`, `:expired`, `:topic_not_allowed` or
  `:check_failed`. It does not raise or exit. The option `timeout` (default 6 s) is the time
  that the caller waits.
- `Publisher.new_deadline()` is a monotonic time 2 s from now.
- `Publisher.status()` returns `:connected` or `:not_connected`. It reads an ETS table and never
  waits for the process.
- The behaviour has only `connect/1` and `publish/4`. It has no subscribe and no disconnect: the
  app never sends a stop call to a client, it kills the client.

Start and supervision (P3.1, P3.2):

- The application starts the process after the ingest supervisor and before the endpoints, only
  when the app env `:publish` has `enabled: true`. The app env `:start_publisher` with the value
  `false` switches it off. Only `config/test.exs` sets it, and no value of it can switch the
  process on.
- It has its own `one_for_one` supervisor (id `MqttLens.PublisherSupervisor`) with the restart
  type `:temporary`, with the default restart limit of `Supervisor`. After many failures of the
  process this supervisor stops, and the app continues. Sends are then refused with
  `not_connected` until a restart of the app.

Connection (P3.3 to P3.7, P3.11):

- `host`, `port`, `protocol_version` and the TLS options come from `[broker]`
  (`Broker.Connection.tls_opts/1`), the client ID and the credentials from `[publish]`. The
  session is clean, there is no Will message, the process never subscribes and it drops each
  message that it receives. The connect timeout is 10 s.
- The TCP options are those of P3.11.
- The connect properties have `Maximum-Packet-Size` 65 536 bytes. Thus the broker cannot send a
  large packet to this connection.
- The backoff is `MqttLens.Broker.backoff/1`. The retry count goes back to 0 after the
  connection stayed up for 60 s. A connection that is not up is refused at once
  (`not_connected`), also during a connect.
- A guard process kills the client when the send process ends, also when the send process is
  killed. Thus a client that hangs cannot send later for a process that is gone.

Send (P3.9, P3.10, P3.12, P4.4, P4.5, P4.12):

- The process checks in this sequence: a client exists (`not_connected`); the topic and the
  payload are binaries and the deadline is an integer (`check_failed`); the topic is a valid
  topic name and `allowed_topics` of its own copy permits it (`topic_not_allowed`); the deadline
  is not over (`expired`).
- The call of the client runs in a helper process with a limit of 3 s. The adapter sets QoS 0
  and retain `false`. With MQTT 5 the message has the expiry of 5 s.
- Each result that is not `ok` (an error, an exit or no answer) is `unknown`. It also ends the
  client, and a new connection starts after the backoff. Thus the next send does not go to a
  client that stops. Nothing is sent again.
- A missing process is `not_connected`. After the caller gave the request to the process, each
  exit and the time limit of the caller are `unknown`.

Log events `publish_connected` and `publish_disconnected`:
[observability](/architecture/observability.md), "Audit of sending". No log line, crash report
or status of the process has a topic, a payload, a user or a password.

Not built: the send state in the send form (P3.8). `/readyz` does not change. Tests:
`test/mqtt_lens/publisher*_test.exs` and `test/mqtt_lens/broker/connection_test.exs`.
`MqttLens.Publisher`, the two client modules and `MqttLens.Broker.Connection` are in the gate of
`scripts/ci/coverage.sh` (ml-orl.7, PR #200).

# 4. The send events

Sending has three LiveView events. They are in the allow-list of `MqttLensWeb.LiveEvents` and
obey the event rule of [authorization](/features/authorization.md).

| Event | Parameters | Effect |
|---|---|---|
| `prepare_publish` | `topic`, `payload` | Checks the request and keeps one draft on the server. Sends nothing. |
| `confirm_publish` | `draft` | Takes the draft with this ID, does all checks again and sends it. |
| `cancel_publish` | none | Removes the draft. |

## Request

- P4.1 The topic is a full topic name: 1 to 1 024 bytes, valid for `Topic.validate_topic/1`
  (thus with no `+` and no `#`), with no `$` at the start and with no character of the display
  escape set for topic names ([web security](/features/web-security.md)). Else the reason is
  `topic_invalid`. The app does not trim or change the topic.
- P4.2 The payload is valid UTF-8 text of 0 to `max_payload_bytes` bytes. A longer payload has
  the reason `payload_too_large`. The first version has no hex input and no file upload.
- P4.3 The app sends the exact bytes of the `payload` parameter that the server received. It
  does not trim them, change line ends or format JSON. The `payload` parameter is the only
  exception to the limit of 1 024 bytes for an event parameter: its limit in
  `MqttLensWeb.LiveEvents` is 16 384 bytes.
- P4.4 QoS is always 0. No event has a QoS parameter. Reason: with QoS 1 the MQTT client can
  send the message again, and a device can then act two times.
- P4.5 Retain is always `false`. No event has a retain parameter, and no user can set it.
  Reason: a retained message stays in the broker and acts on each device that connects later.
- P4.6 An event with one more key (for example `qos` or `retain`) is rejected with
  `unexpected_key`. A value that is too long for P4.1 or P4.3, or that is not UTF-8, is rejected
  too. `MqttLensWeb.LiveEvents` does this, as for each other event. LiveView itself adds some
  keys. Only these keys are dropped, and their values are never read:

  | Event | Binding | Dropped keys |
  |---|---|---|
  | `prepare_publish` | `phx-submit` of the form | `_unused_topic`, `_unused_payload` |
  | `confirm_publish` | `phx-click` of a button | `value` |
  | `cancel_publish` | `phx-click` of a button | `value` |

  The submit button of the form has no `name`.
- P4.7 The form has no `phx-change`, so no form recovery sends a payload after a reconnect.
  Query parameters never fill the form. No HTTP route sends a message.

## Confirmation

- P4.8 After `prepare_publish` the page shows the topic, the number of bytes, the payload,
  `QoS 0` and `not retained`. The server makes these values from the draft, so the user sees what
  the app will send. The page has the buttons `Send` and `Cancel`. The topic and the payload
  obey these rules:
  - They have the escape rule for **topic names**, not the rule of the payload views. Thus each
    line feed, tab and variation selector shows as a mark, for example `⟨U+000A⟩`.
  - Each space at the start or at the end, and each white space character that is not the usual
    space (U+0020), shows as a mark, for example `⟨U+0020⟩`.
  - The page does not join two or more spaces into one.
  - A payload can have the text of a mark. The number of bytes is then larger than for the real
    character.
- P4.9 A page has at most one draft. A new `prepare_publish` replaces it. The draft has a random
  ID of 128 bits and is valid for 60 s. It is only in the memory of the LiveView process.
- P4.10 `confirm_publish` removes the draft from the page **before** all checks. Thus a double
  click or a repeated event finds no draft (`draft_missing`) and sends nothing.
- P4.11 A reconnect or a reload starts a new LiveView process with no draft. Thus the browser
  cannot send an old confirmation again.

## Checks

One function does all checks, and each send goes through it. It does them in this sequence and
stops at the first failure. `prepare_publish` does checks 1 and 3 to 7. `confirm_publish` does
all.

| # | Check | Reason of the refusal |
|---|---|---|
| 1 | The limit of the user permits the event (section 5). | `rate_limited` |
| 2 | The page had a draft with this ID, and it is not older than 60 s. | `draft_missing`, `draft_expired` |
| 3 | Sending is on. | `sending_off` |
| 4 | The session is valid. The app reads it from `Auth.Sessions` again; it does not use the values of the page. | `session_ended` |
| 5 | The send window is open (section 7). | `window_closed` |
| 6 | The topic and the payload obey P4.1 and P4.2. | `topic_invalid`, `payload_too_large` |
| 7 | The permission of the session permits the topic, and `allowed_topics` permits it. | `not_permitted`, `topic_not_allowed` |
| 8 | The limit of the full app permits the send (section 5). | `rate_limited_total` |
| 9 | The send connection is up. | `not_connected` |
| 10 | The app wrote the audit line of the start (section 6). | `audit_failed` |
| 11 | The deadline is not over (P3.9). | `expired` |

- P4.12 The process of the send connection checks `allowed_topics` one more time, with its own
  copy of the list. A failure is `refused` with the reason `topic_not_allowed`. Thus a fault in
  the page or in the role check cannot send to a topic that the deployment does not permit.
- P4.13 A check that raises or gets no answer is a refusal with the reason `check_failed`. This
  is only for the time before the call of the MQTT client. After it, P3.10 applies.
- P4.14 The page shows the form only to a user with a permission to send. This is not a
  control: the checks above also run for a user who sees no form.

## Send function and checks (as built)

ml-orl.7, PR #200. **No page calls `MqttLens.Publish` yet** (ml-orl.8), and a release does not
start with `enabled = true` (P2.7). Thus no release can send.

Modules: `MqttLens.Publish` (`lib/mqtt_lens/publish.ex`), `MqttLens.Publish.Draft`
(`lib/mqtt_lens/publish/draft.ex`) and `MqttLens.Publish.Limits`
(`lib/mqtt_lens/publish/limits.ex`, section 5).

Interface:

- `prepare(page, topic, payload)` returns `{:ok, draft}` or `{:refused, reason}`. It does checks
  1 and 3 to 7 and sends nothing. A success writes no audit line.
- `confirm(page, draft_id, draft)` returns `:sent`, `:unknown` or `{:refused, reason}`. It does
  checks 1 to 11. `draft` is the value that the page had, or `nil`.
- `page` is a map with `:current_user` (`sub`, `roles`), `:session_ref` and `:send_access` (the
  0-arity function of the session). A map with a key that is missing gives `check_failed`.
- `reason` is an atom of the table above, or `audit_failed`. The two functions do not raise or
  exit, and they leave no message in the mailbox of the caller.
- `Publish.Draft` has `id` (32 lower-case hexadecimal digits, 128 random bits), `topic`,
  `payload` and `made_at` (monotonic time in ms). `inspect/1` shows no topic and no payload.

Checks:

- The function reads the app env `:publish` at each event. Only `enabled: true` is on (check 3).
- P4.1: check 6, in the sequence of the table. The function does not change the topic.
- P4.2: check 6 counts the bytes against `max_payload_bytes`. A limit that is not an integer is
  `check_failed`.
- P4.3: the function gives the bytes of its argument to the draft and to the send connection
  with no change. The limit of 16 384 bytes for the event parameter in `MqttLensWeb.LiveEvents`
  is not built, because the send events are not built.
- P4.9: the function makes the draft with its ID, and check 2 refuses a draft that is older than
  60 s (`draft_expired`), and a value that is no draft with this ID (`draft_missing`). An ID and
  a draft that are both `nil` are no draft. To keep at most one draft, and to remove it before
  the call (P4.10), is the work of the page (ml-orl.8). Two calls of `confirm/3` with the same
  draft value give two sends.
- P4.12: the send process does this check ("Send connection (as built)").
- P4.13: each check that raises or gets no answer is `check_failed`, with no detail. An error
  from the session read is `session_ended`. A different bad answer is `check_failed`.
- A helper process reads the session (check 4). The function kills it at the deadline. The helper
  catches each error and logs nothing. When the caller is killed during the read, the helper ends
  with the read, after at most 5 s (the limit of `Auth.Sessions`).
- `Publisher.publish/4` gets the deadline of check 11, and its `{:refused, reason}` goes to the
  caller with no change. It gets as `timeout` the time until 5 s after the start of `confirm/3`,
  so that 1 s stays for the result line.

Choices where the rules give no answer (the test-author chose the strict one; the orchestrator
accepted them):

1. A payload that is not valid UTF-8 text is `check_failed`, because the table has no reason for
   it.
2. When `draft_id` is not the ID of the draft, the audit line has `topic` and `payload_mac`
   `null`, also when the page has a different draft.
3. P5.2: each refused event takes a token. An event that is refused with `rate_limited` finds no
   token and takes none, so a bucket is never below 0.
4. The deadline of 2 s is for all checks together, also in `prepare/3`. It starts with the call.
5. The limit of 6 s of P3.9 includes the two audit lines (see the known limit below).
6. A refusal of checks 1 to 3 has the user of the page in its audit line, because the session is
   not read yet. So does each other refusal before check 4 passes. After it, the line has the
   values of the session.
7. A failure of the limits or of the audit writer does not stop the app
   ([supervision tree](/architecture/supervision-tree.md), "Sending supervisor").

Known limit: a call of the audit writer has a limit of 1.5 s. When the writer gives no answer at
all to the result line, `confirm/3` can take a little more than 6 s (about 6.5 s).

Tests: `test/mqtt_lens/publish_*_test.exs` and `test/mqtt_lens/publish/limits_test.exs`.
`MqttLens.Publish` and `MqttLens.Publish.Limits` are in the gate of `scripts/ci/coverage.sh`.

## Cross-site protection (T9)

- P4.15 Sending uses the LiveView WebSocket only. The upgrade needs the session cookie, the
  CSRF token and an origin of the `check_origin` list
  ([web security](/features/web-security.md), [sessions](/features/sessions.md)). With sending,
  a failure of these controls changes the state of a device, not only a view. A test must show
  that an event with a wrong origin, no session or no CSRF token does not get to the page.

# 5. Limits

- P5.1 Payload: `max_payload_bytes`, default 4 096. The maximum of 16 384 keeps a form event
  below the WebSocket limit of 64 KiB, because the browser can write one byte as three.
- P5.2 For each user (`sub`, over all sessions): `user_events_per_minute`, default 20, with a
  burst of 10. Each `prepare_publish` and each `confirm_publish` counts, also a refused one. A
  send has two events, so the default permits 10 sends per minute.
- P5.3 For the full app: `total_sends_per_minute`, default 30, with a burst of 10. Only a
  `confirm_publish` that passes checks 1 to 7 counts. Thus a user with no permission cannot use
  up the limit of the others.
- P5.4 If the limit process does not run, the app refuses the send.
- P5.5 The event limits of the page (20 events per second, 100 waiting messages) also apply.
- P5.6 One process counts the limits of P5.2 and P5.3, one event after the other. Thus events
  that come at the same time cannot go above a limit. It keeps a bucket until the bucket is full
  again, also when this takes more than 5 minutes. Sending does not use `MqttLens.RateLimit`:
  its read and write of a bucket are two steps, and it removes a bucket after 5 minutes with no
  use. With `total_sends_per_minute = 1` that gives the full burst back too early. After a
  restart of the process, each bucket is full.

## Limits (as built)

ml-orl.7, PR #200. `MqttLens.Publish.Limits` is one GenServer.

- P5.1: check 6 applies `max_payload_bytes`.
- P5.2: `take_user(sub)` is check 1. A bucket has 10 tokens when it is full. A limited event takes
  no token. The amounts are integers, so one token comes back in 60 000 / rate ms.
- P5.3: `take_total()` is check 8, after checks 1 to 7. A send that check 9, 10 or 11 refuses has
  already taken its token.
- P5.4: when the process does not run or gives no answer in the time, the call returns
  `:no_answer`, and the send function refuses with `check_failed`.
- P5.5 is not built. It is a property of the page (ml-orl.8).
- P5.6: the process counts one event after the other. Each 60 s it removes only the buckets that
  are full again. It does not use `MqttLens.RateLimit`.

# 6. Audit

- P6.1 The app writes one `publish_result` line for each send and for each refusal. Before a send
  it also writes one `publish_start` line with the same `send_id` (check 10). A
  `prepare_publish` that passes all checks writes no line. There are only three exceptions:
  - The app cannot write the line (P6.6, P6.7).
  - Many `rate_limited` refusals share one line (P6.8).
  - A malformed event has a different line (P6.9).
- P6.2 Fields: `event`, `send_id`, `time` (UTC, milliseconds), `sub`, `session_ref` (P6.12),
  `roles`, `topic`, `size`, `qos`, `retain`, `stage` (`prepare` or `confirm`), `result`, `reason`,
  `payload_mac` and `anonymous` (the mode of the send connection). `send_id` is a new random value
  of 128 bits for each event that the app handles, and it is no secret. `result` is `sent`,
  `refused` or `unknown`. `reason` comes from the fixed list of section 4, and only `refused` has
  one. `publish_start` has no `result` and no `reason`. A field with no value is `null`, for
  example `topic` and `payload_mac` when there is no draft. For `session_ended`, `sub`, `roles`
  and `session_ref` are the values that the page got when it started.
- P6.3 The topic is in the line, because the user entered it and the audit needs it. If the
  topic is not valid (P4.1), `topic` is `null`. Topic names from the broker stay out of the log.
- P6.4 The payload is never in a log (T17). A plain hash of a short payload is easy to guess, so
  the line has no plain hash. `payload_mac` is an HMAC-SHA-256 over the 16 bytes of the `send_id`
  and then the payload. Its key comes from `secret_key_base`, and the app uses it only for this
  purpose. Because of the `send_id`, two equal payloads have different values. Thus a sender who
  can read the log cannot compare them with the values of their own messages. A person with
  the secret can check if a known payload was sent.
- P6.5 The line is one JSON object on standard output, with all control and invisible
  characters escaped. Thus a topic or a `sub` cannot make a false line. The line does not go
  through the Elixir `Logger`, because the overload protection of the `Logger` can drop lines
  with no error.
- P6.6 **No audit line, no send.** The app writes `publish_start` and waits for at most 1 s
  until standard output accepts it. On an error or a timeout the app does not send
  (`audit_failed`). It then logs the event `publish_audit_failed` through the `Logger`, with the
  `send_id` and the field `line` = `start`, and with no topic and no `sub`. It tries to write no
  `publish_result` line. After a timeout, the `publish_start` line can still come out later.
- P6.7 If the app cannot write a `publish_result` line, it logs `publish_audit_failed` with the
  `send_id` and `line` = `result`. A refusal stays a refusal. After a send, the message is
  possibly already sent, and the page shows the result `unknown`. Thus a `publish_start` line with
  no `publish_result` line has one of two meanings:
  - A `publish_audit_failed` event with the same `send_id` and `line` = `start` exists: not sent.
  - Each other case: the result is not known.
- P6.8 Refusals with `rate_limited` give at most one line for each user in one minute, with the
  number of refusals in the field `count`. Thus a user cannot fill the log, and each refusal
  counts.
- P6.9 A malformed event (P4.6) gives the usual `authz_denied` line, not a `publish_result` line.
- P6.10 The parameter filter of Phoenix has the key `payload`, so that no debug log has a
  payload. Crash reports have no draft and no payload.
- P6.11 The app does not store the audit log. The deployment must collect standard output and
  keep it where the senders cannot change it.
- P6.12 `session_ref` shows which session of a user sent the message. It is a random value of 64
  bits that the server makes at login and keeps in the session. It is not the session token, not
  the hash of the token and not the `live_socket_id`, and it gives no access. The
  `login_success` event gets the same field.

## Audit writer (as built)

ml-orl.4, PR #193, module `MqttLens.Audit` (`lib/mqtt_lens/audit.ex`). `MqttLens.Publish` calls
it (ml-orl.7, PR #200), and the application starts it only with `enabled = true`. No page calls
`MqttLens.Publish` yet, and a release does not start with `enabled = true`. Thus a release writes
no audit line now. P6.11 is a task of the deployment.

Audit of the checks (as built, ml-orl.7):

- P6.1: each refusal of `prepare/3` or `confirm/3` and each send has a `publish_result` line. A
  `prepare/3` that passes writes no line. A refusal with `audit_failed` has no line.
- Each call makes a new `send_id`. The two lines of one send have the same one.
- P6.2: `sub`, `roles` and `session_ref` are the values of the page until check 4 passes, then
  those of the session. With `draft_missing`, `topic` and `payload_mac` are `null`. A payload
  that is not a binary is `null`.
- P6.6: no `publish_start` line, no call of the send connection.
- P6.7: a refusal stays a refusal. A `sent` result with no result line becomes `unknown`.

P6.12 (as built, ml-orl.6, PR #197): `session_ref` is 16 lower-case hexadecimal digits from
`:crypto.strong_rand_bytes(8)`. `Auth.Sessions` makes it for each new session, also with sending
off, and ignores a value from its caller. The line of `login_success` keeps its text and ends
with ` session_ref=<ref>`. The page has it in the assign `session_ref`, and `MqttLens.Publish`
puts it in the audit lines.

Interface:

- `new_send_id/0` gives 16 random bytes.
- `publish_start(fields)` and `publish_result(fields)` return `:ok` or
  `{:error, :audit_failed}`. They do not raise or exit, also when the writer does not run.
- The caller gives `send_id`, `sub`, `session_ref`, `roles`, `topic`, `payload`, `stage`,
  `anonymous` and, for a result, `result` and `reason`. The writer sets `event`, `time`, `size`,
  `qos` (0), `retain` (`false`) and `payload_mac`. `publish_start` ignores `result` and
  `reason`.
- The writer does not start without a `secret_key_base` of 64 bytes or more.

Details that the code adds (as built):

- P6.2: `send_id` is 32 and `payload_mac` 64 lower-case hexadecimal digits. `count` is only in
  a `rate_limited` line. A `reason` that is not in the list of section 4 (`audit_failed` has no
  line), a `refused` result with no reason, or a `sent` or `unknown` result with a reason gives
  `{:error, :audit_failed}` and no line.
- P6.3: the writer checks the topic with the rules of P4.1 itself. A topic that is not valid is
  `null`.
- P6.4: the key is HMAC-SHA-256(`secret_key_base`, label
  `mqtt-lens publish audit payload_mac v1`). `payload_mac` is HMAC-SHA-256(key, the 16 bytes of
  `send_id` and then the payload). With no payload, `size` and `payload_mac` are `null`.
- P6.5: the line is ASCII only, with `\uXXXX` escapes (also for DEL), so it does not depend on
  the locale of standard output. One line with its line feed is one write request.
- P6.6 and P6.7: each line has a limit of 1 s. At most 10 write requests wait in standard
  output, and at most 1 000 lines wait in the writer for a free place. More lines fail at once.
  The writer does not block while it waits. A request that is in standard output keeps its
  place after its time limit, until the device answers.
- P6.8: a `rate_limited` refusal gives `:ok` at once. The window of 60 s for a `sub` starts at
  its first refusal, and one line comes at the END of the window. The line has the values of the
  first refusal (also its `send_id` and `time`) and `count`. A stop of the writer by its
  supervisor writes the lines that wait. If this line cannot be written, the writer logs
  `publish_audit_failed` with the `send_id` of the first refusal and `line=result`.
- The log event `publish_audit_failed` is in
  [observability](/architecture/observability.md), "Audit of sending".
- P6.10: the parameter filter has the key `payload`. The crash report and the status of the
  writer show no key and no value of an event (`format_status/1`).
- Known limit, not tested: after a failure the caller logs with the `Logger`. If standard output
  is blocked and many events come, the overload protection of the `Logger` can possibly make
  this call wait longer than 1 s. No send occurs in this case.
- Tests: `test/mqtt_lens/audit_test.exs`, `audit_failure_test.exs`, `audit_stdout_test.exs` and
  `audit_limits_test.exs`. The module is in the gate of `scripts/ci/coverage.sh` (ml-orl.7, PR
  #200).

# 7. Loss of access

The app reads the groups of a user only at login ([authorization](/features/authorization.md)).
For sending, the time between two reads of the groups must be short. The send window gives this
limit.

**The send window is a control for old groups only.** It is no proof that the user is present.
With an active session at the provider, a new login can need no password and no action of the
user. Thus a script in the page, or a person at an open browser, can open a new window again and
again. P7.8 is the optional control for this.

- P7.1 A user can send only in the first `send_window_minutes` (default 15) after the login. The
  time starts when the server makes the session. Activity does not make it longer. P7.8 can make
  the window shorter, never longer.
- P7.2 After this time the page shows `Log in again to send.` with a link to the normal login. A
  new login reads the groups again and makes a new session. Reading does not change.
- P7.3 The check runs at `prepare_publish` and at `confirm_publish`. A draft does not make the
  time longer.
- P7.4 The app stores no access token and no refresh token for this. Thus a stolen session store
  gives no access to the provider.
- P7.5 A logout or a deleted session stops sending at once (check 4).
- P7.6 To stop all sending at once, the operator sets `enabled = false` and restarts the app, or
  only stops the app. A restart ends all sessions.
- P7.7 Deployment requirement: the provider must give the current groups at each login. A
  provider that copies the groups from a second provider can have old values. It can also keep
  the groups of its own session: then each login with no password gives the old groups and a new
  send window. The limit is then the life of the session at the provider, not the send window. In
  these cases the operator must remove the user at the provider that the app uses, and end the
  session there.
- P7.8 With `require_fresh_login = true`, the send window needs a real new login:
  1. The link of P7.2 goes to `/auth/login?send=1`. For this path the login request has the
     parameter `max_age` with the send window in seconds. Each other login does not change.
  2. The server reads the claim `auth_time` from the checked ID token, at each login. The send
     window ends at the earlier of two times: the start of the session plus the window, and
     `auth_time` plus the window.
  3. If `auth_time` is missing, is not an integer or is more than 60 s in the future, the send
     window of this session is closed.

  The check on the server is the control. The parameter alone is not sufficient, because the
  user can remove it from the URL. For the same reason `prompt=login` is not sufficient. The
  provider must set `auth_time` to the time of the real login. The setting does not stop a script
  that sends while the window is open.

## Send window (as built)

ml-orl.6, PR #197. The session has the send window. The send function checks it (ml-orl.7, PR
#200). The send events and the send form are not built.

- `MqttLens.Auth.Oidc.send_window_ms(claims, publish, now_ms)` gives the length of the window of
  a new session in milliseconds. `0` is a closed window. Only `enabled: true` with
  `send_window_minutes` from 1 to 60 gives a window. Only `require_fresh_login: false` turns the
  check of `auth_time` off.
- P7.1: `AuthController` calculates the length immediately before it makes the session.
  `Auth.Sessions` sets the end of the window from its own monotonic clock at create. No event
  and no activity changes it.
- Known limit: the window can end up to 5 s later than `auth_time` plus the window (and than
  the login plus the window), because the call that makes the session can take that long.
- P7.3, **only the session part**: `Auth.Sessions.send_access(token)` reads the values again
  and returns `{:ok, %{sub, roles, session_ref, publish_scope, send_window}}`, where
  `send_window` is `{:open, left_ms}` or `:closed`. The call is not an activity. A LiveView has
  the 0-arity function `send_access` in its assigns. `Publish.prepare/3` and `confirm/3` check
  the window (check 5). The events `prepare_publish` and `confirm_publish` are not built
  (ml-orl.8).
- P7.4: the app keeps no access token and no refresh token. This did not change.
- P7.5: for a session that is deleted, expired or unknown, `send_access/1` returns an error.
  Check 4 of the send function then refuses with `session_ended` (ml-orl.7).
- P7.8, with sending on and `require_fresh_login = true`:
  - `GET /auth/login?send=1`, with the exact value `1`, adds `max_age` (the send window in
    seconds) to the login request. Each other login request does not change. With sending off
    or with `require_fresh_login = false` there is no `max_age`.
  - At each login the window ends at the earlier of the login plus the window and `auth_time`
    of the ID token plus the window. A missing or non-integer `auth_time`, or one that is more
    than 60 s in the future, gives a closed window.
- Not built: P7.2 (the text on the page and its link). Thus no page has the link to
  `/auth/login?send=1`.

# 8. Feedback to the user

A QoS 0 send has no answer from the broker. The app knows only that it gave the message to the
network connection. The page never says "delivered", "received" or "done".

| Result | Text |
|---|---|
| `sent` | `Given to the broker connection at <time> UTC. The app cannot know if or when the broker or a device receives it. A device can get it late.` |
| `unknown` | `The result is not known. The message was possibly sent. Check before you send it again.` |
| `not_connected` | `Not sent. The app has no connection to the broker for sending.` |
| `window_closed` | `Not sent. Log in again to send.` |
| `not_permitted`, `topic_not_allowed` | `Not sent. You cannot send to this topic.` |
| Each other reason | `Not sent.` and a fixed text for the reason. |

- P8.1 No text has a detail of the broker, a role name or a filter.
- P8.2 A `draft_missing` refusal does not replace the text of the send before it. Thus a double
  click does not show `Not sent.` for a message that the app sent.
- P8.3 If the user can read the topic and the app subscribes to it, the message can come back
  through the read connection. The page shows it as each other message. It does not mark it as
  the message of the user, because each other client can send the same bytes.
- P8.4 If the user cannot read the topic, the page says so in the confirmation step and shows no
  message of this topic. `publish` gives no read access.
- P8.5 The broker can refuse a QoS 0 message with no answer. Thus a wrong broker permission can
  look like `sent`. The operator tests each allowed topic after a change of the settings.

# Acceptance

The implementation has one test or more for each rule with a number (P1.1 to P8.5), except the
rules for the operator (P1.1, P6.11, P7.6, P7.7, P8.5) and the limits of P3.13. The tests send
each event with a forbidden topic, with an expired window and with a deleted session, and check
that the MQTT client gets no call.

One integration test stops the network between the app and the broker, sends a message and opens
the network again after 15 s (the timeout of P3.11 is 5 s). The broker gets no message. The page does
not show `Not sent.` for it.

# Owner decisions (2026-12-29)

This is the only list of the owner decisions about the questions of the draft. Each answer is
equal to the recommendation of the draft, and the text above uses it.

1. **Send window.** The window is 15 minutes after the login. `require_fresh_login = false` for
   test topics: the login can have no question for the user, when the session at the provider is
   active. The window then limits only old groups. Set it to `true` before a real device acts on
   a message (P7.8).
2. **Retained messages.** A user cannot send one. If it becomes necessary, it gets its own role
   key and its own setting, default off.
3. **Payload in the audit log.** The log has `payload_mac` only, not the payload (T17).
4. **Storage of the audit log.** The deployment keeps it for 90 days or more, apart from the
   pod, and this works before sending is on.
5. **Limit of option A.** `publish.anonymous = true` is not for a topic on which a real device
   acts. Use option A only for test topics on which no device acts, and option B for all others.
   The app cannot check this.

# Citations

1. [Decision 0016](/decisions/0016-publish-opt-in.md)
2. [Threat model](/architecture/threat-model.md)
3. [Authorization](/features/authorization.md)
4. [Broker ingest](/features/broker-ingest.md)
5. [Observability](/architecture/observability.md)
6. [Sessions and socket lifetime](/features/sessions.md)
7. [Web security](/features/web-security.md)
