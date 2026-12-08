---
type: feature
title: Broker ingest
description: Broker-neutral MQTT connection, the subscribe-only broker user, and subscriptions.
status: draft
tags: [mqtt, broker]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T09:00:00Z
x-mqttlens-source: docs/DESIGN.md §7.1-7.2
x-mqttlens-beads: [ml-6rc.1]
---

# Broker requirements

The app works with each MQTT broker that meets these requirements. The app has no
broker-specific code. EMQX is the reference and test broker
([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).

- The broker supports MQTT 3.1.1 or MQTT 5.0. The app uses only standard MQTT: CONNECT with
  username and password, SUBSCRIBE, retained messages, PUBLISH from the broker to the app.
- The broker can give one user a permission to subscribe and no permission to publish
  (see "Subscribe-only broker user").
- The app does not use the broker's HTTP API or admin API.
- The app does not need `$SYS` content. If `$SYS/#` is subscribed, the app shows these topics
  as normal topics. It does not read or parse their payloads.
- The app does not use broker extensions (for example shared subscriptions or broker-specific
  topic prefixes).

# Broker connection (T19)

- One `emqtt` client under the supervisor. Client ID `mqtt-lens-<pod-name>`. Clean session
  (MQTT 3.1.1) or clean start (MQTT 5.0).
- `protocol_version` in the config is a string: `"5.0"` (default) or `"3.1.1"`. Any other
  value (also the integer `5`) stops startup (fail closed).
- The broker has authentication on for this user. We recommend a dedicated listener.
- TLS to the broker is optional inside the cluster. It is required for a broker outside the
  cluster, with `verify: :verify_peer` and hostname checks.
- The password is read from a file (a mounted Kubernetes Secret). It is not in an env var or a log.
- Reconnect with exponential backoff and jitter (1 s → 60 s). The supervisor restarts the client on a crash.

## Subscribe-only broker user (broker-neutral rule)

**The broker user of mqtt-lens can subscribe, and it cannot publish.** This is a rule for
every broker, not only for EMQX.

- The broker denies publish to `#` for this user.
- The broker allows subscribe only to the configured `subscribe_roots`.
- If the app has a bug, the broker still blocks publish (defense in depth, T19).
- The deployment configures this in the broker. The repository gives examples only.

Examples (not requirements):

- EMQX (reference): an authorization rule for the user: deny `publish` on `#`, allow
  `subscribe` on each root.
- Mosquitto: an `acl_file` entry for the user with `topic read <root>` for each root and no
  `write` or `readwrite` entry.

Publish after the beta does not change this rule. Publish uses a second connection with a
second broker user ([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)). The read
connection stays subscribe-only.

# Subscriptions

- `subscribe_roots` in the config (default `["#"]`), QoS 0.
- `$SYS/#` only if the config asks for it. The `#` root does not get `$SYS` topics (MQTT rule).
- At startup, retained messages arrive with the subscription and fill the tree.

# Reference setup: EMQX

EMQX 6.2.2 is the reference and test broker ([decision 0011](/decisions/0011-reference-broker-emqx.md)).
`make integration` runs it in Docker with a user that has the subscribe-only ACL above.

# Concerns and open questions

1. **Broker without per-user publish deny.** If a broker cannot deny publish for one user, the
   T19 control is gone. The app cannot check the ACL, because it never publishes. The
   deployment owner must accept this risk in writing. Open: does the beta README say this?
2. **Client certificate authentication.** Only username and password are in scope. Open: is
   MQTT client certificate (mTLS) authentication necessary after the beta?
3. **MQTT 3.1.1 not tested.** CI tests only the reference broker. Open: does `make integration`
   also test `protocol_version = "3.1.1"`?

# Citations

1. [Resource safety](/architecture/resource-safety.md)
2. [emqtt without QUIC](/decisions/0004-emqtt-without-quic.md)
3. [Reference broker EMQX](/decisions/0011-reference-broker-emqx.md)
4. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
