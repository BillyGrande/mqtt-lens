---
type: decision
title: Anonymous broker access as an explicit opt-in
description: The key anonymous = true in [broker] lets the app connect with no username and no password. It is an exception to the subscribe-only broker user rule of decision 0013. The default stays fail closed.
status: draft
tags: [mqtt, broker, security]
generated:
  by: claude-opus-5-6
  at: 2026-12-28T18:40:00Z
x-mqttlens-beads: [ml-mna.7, ml-mna.7.4, ml-mna.7.8, ml-mna.7.9, ml-mna.7.10, ml-mna.8, ml-40j.8, ml-40j.10, ml-orl, ml-orl.1]
---

# Context

Owner decision 2026-12-08 (task ml-mna.7). Some users of the v0.1 beta have a broker that
allows a connection with no username and no password. Before this decision, the app required
`username` and the secret file `mqtt_password` (fail closed). With such a broker the app could
not start.

[Decision 0013](/decisions/0013-broker-and-provider-agnostic.md) says that the broker user of
the app is subscribe-only, for every broker (T19). With anonymous access the app has no broker
user of its own. Thus the broker cannot give a subscribe-only rule to the app only.

# Decision

1. The `[broker]` table gets the key `anonymous` (boolean, default `false`).
2. `anonymous = false` (the default): `username` and `mqtt_password` stay required. A missing
   `username` stops startup (fail closed). For `mqtt_password`, a missing entry, an empty or
   whitespace-only file, a directory, a broken symlink or a file that the app cannot read
   stops startup (fail closed). This does not change. See [broker ingest](/features/broker-ingest.md),
   "The `mqtt_password` entry".
3. `anonymous = true`: `username` must not be set, and an entry with the name `mqtt_password`
   (a file, also an empty file, a directory or a symlink, also a broken symlink) must not
   exist. Either one stops startup. A value that is not a boolean stops startup.
4. `anonymous = true` is an exception to the subscribe-only broker user rule of decision 0013,
   point 2. The app cannot make the broker deny publish for the app only. The rule
   "No Will message" does not change.
5. With `anonymous = true` the app logs one `INSECURE:` warning (log event
   `broker_anonymous`) at each start of the application.
6. No default config and no file that runs as it is sets `anonymous = true`: the user must
   write the key. One documentation example shows it: the chart README
   (`deploy/helm/mqtt-lens/README.md`), with a risk text and `tls = true`. Each other file that
   sets it must be clearly for local test only. The reason does not change: the default stays
   fail closed, and nobody gets anonymous access without a clear choice.
   **Changed by an owner decision on 2026-12-23 (ml-40j.10).** The earlier
   text was: "No shipped example or default config sets `anonymous = true`. The one exception
   is a file that is clearly for local test only."
7. The deployment owner accepts the risk in writing for each production use.
8. Details: [broker ingest](/features/broker-ingest.md), "Anonymous broker access (opt-in)".
9. `anonymous = true` in `[broker]` does not permit sending. The planned send function on an
   anonymous connection needs its own opt-in
   ([decision 0016](/decisions/0016-publish-opt-in.md), 2026-12-28). It is not in the code. The
   rules of this decision for the read connection do not change.

# Consequences

- [Broker ingest](/features/broker-ingest.md) names the exception in "Broker requirements"
  and in "Subscribe-only broker user".
- The [threat model](/architecture/threat-model.md) names the T19 effect and a residual risk.
  The residual risk includes a client ID takeover by any client that reaches the broker.
- We recommend that the deployment denies publish for all anonymous clients on the broker, if
  the broker can do this. This is a partial T19 control. It does not stop a client ID takeover.
- We recommend a `client_id` that is not easy to guess, and that the broker denies subscribe
  to `$SYS/#` for all anonymous clients. This control is weak: the `client_id` is not a secret
  (it is in the ConfigMap), and some brokers show client IDs in `$SYS` connect events. See
  [broker ingest](/features/broker-ingest.md), "Client ID takeover".
- [Deployment](/architecture/deployment.md): with `anonymous = true` the Secret has no MQTT
  password file.
- Task ml-mna.2 (config) tests the exclusive rule and the warning. Task ml-mna.5 (Broker)
  gives no `username` key and no `password` key to the MQTT client. Task ml-mna.6 (application
  start) calls the warning one time (finding ml-mna.7.1).

# Concerns and open questions

1. **README and BETA notice.** Open: does the README or the BETA notice name
   `anonymous = true` as unsafe for production?
2. **Log event list.** Closed (ml-mna.7.10): the log event `broker_anonymous` is in
   [observability](/architecture/observability.md) (PR #61).
3. **Layout list.** Closed (ml-mna.7.10): the layout list in [OKF specs](/process/okf-specs.md)
   names 0014 (PR #61).

# Citations

1. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Threat model](/architecture/threat-model.md)
4. [Deployment](/architecture/deployment.md)
5. [Sending payloads as an explicit opt-in](/decisions/0016-publish-opt-in.md)
