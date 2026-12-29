---
type: decision
title: Sending payloads as an explicit opt-in (option A)
description: PLANNED, not in the code. Users with a publish role can send payloads. The app can also use an anonymous broker (option A). The default is no sending. A second broker user with a narrow ACL (option B) stays the recommended control.
status: approved
tags: [mqtt, publish, authz, security]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-29T08:03:17Z
verified:
  - by: human:BillyGrande
    at: 2026-12-29T08:03:17Z
x-mqttlens-beads: [ml-orl, ml-orl.1, ml-orl.14]
---

# Context

Owner decision 2026-12-28 (epic ml-orl). After the read-only app, users of specific roles can
send payloads, also through a broker with anonymous access. **This is planned. The code has no
publish function now.**

[Decision 0013](/decisions/0013-broker-and-provider-agnostic.md), point 3, already plans the
`publish` key of a role, a second MQTT connection with a second broker user, an audit log and a
threat-model pass. Some brokers have anonymous access and cannot change
([decision 0014](/decisions/0014-anonymous-broker-opt-in.md)). Such a broker has no second user.

# Options

**Option A: send through an anonymous connection.** The broker does not change. The app opens a
second connection with no username and no password.

- For: it works with each broker of decision 0014.
- Against: the broker cannot limit what the app sends. The checks of the app are the only
  control between a user and the devices.

**Option B: send through a separate broker user.** The broker has a second user with a narrow
publish ACL.

- For: the broker blocks each topic that is not in the ACL, also when the app has a fault or the
  pod is compromised.
- Against: the broker must have authentication, an ACL for each user, and TLS.

# Decision

1. **The app supports option A** (choice of the owner), because some brokers cannot change. It
   supports option B with the same code.
2. **The default is no sending.** Without an explicit opt-in the app cannot send. Each wrong
   combination of settings stops the start (fail closed).
3. Sending on an anonymous connection needs its own setting, `publish.anonymous = true`. It is
   separate from `broker.anonymous = true`, from `publish.enabled = true` and from the
   `publish` key of a role. Each of them alone sends nothing.
4. The deployment permits only a small set of test topics (`publish.allowed_topics`). With
   option A these are exact topic names with no wildcard. This list limits all roles.
5. **Option B stays the recommended control** for each broker where a real device acts on a
   message. The same code supports it: only the settings are different.
6. The read connection stays subscribe-only. `allow` and `deny` keep their meaning. A `deny`
   filter also blocks sending, as decision 0013 planned. There is no `deny_publish` key.
7. The first version sends only with QoS 0 and never sends a retained message.
8. No code comes before the owner approves this decision, [publish](/features/publish.md) and
   the "Publish" section of the [threat model](/architecture/threat-model.md). The owner approved
   the three on 2026-12-29.
9. During the implementation, a stop in the code keeps sending off in each release. It goes away
   only after the security review of the code and the M8 security review (ml-627) pass. After
   that, sending stays off in each public deployment until the checks of the threat model, "Checks
   before sending is on", pass.
10. The owner of each deployment that uses option A accepts its residual risk in writing, with the
    list of the allowed topics.
11. Option B needs TLS to the broker. Without TLS the start stops, because the password of the
    second broker user would be readable on the network. Option A starts without TLS, with a
    warning.

# Consequences

- With option A, a fault in the permission check of the app has no second control outside the
  app. The controls inside the app are: two independent topic lists, the confirmation, the
  limits and the audit log. The send window after the login limits only how long old groups have
  an effect.
- The app starts no send after its deadline. It cannot promise that the network or the broker
  does not deliver a message late.
- The app becomes a path from the internet to the broker. Before this decision, a person needed
  access to the broker network to send a message.
- The rule "the app never publishes" changes to "only the send connection publishes, and only
  with the opt-in". The read code gets no send function.
- The sentence of decision 0013 "a bug in the read path cannot publish, because the read user
  has no publish permission in the broker" is true only with a subscribe-only broker user. It
  is not true with `broker.anonymous = true`.
- The start stops with `insecure_http_issuer = true` and sending on. Thus the Docker Compose
  beta cannot send until ml-627.1 is complete.
- The change from option A to option B needs only a broker user, TLS to the broker, a secret file
  and a change of the settings.
- Details: [publish](/features/publish.md).

# Concerns and open questions

The owner answered the questions about publish on 2026-12-29. The answers are in one list:
[publish](/features/publish.md), "Owner decisions (2026-12-29)".

# Citations

1. [Send payloads (publish)](/features/publish.md)
2. [Threat model](/architecture/threat-model.md)
3. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
4. [Anonymous broker access as an explicit opt-in](/decisions/0014-anonymous-broker-opt-in.md)
