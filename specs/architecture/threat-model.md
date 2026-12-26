---
type: architecture
title: Threat model
description: Assets, attackers, threats T1-T20, controls and accepted residual risks.
status: draft
tags: [security, threat-model]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-26T01:13:45Z
x-mqttlens-source: docs/DESIGN.md §2
x-mqttlens-beads: [ml-6rc.1, ml-mna.1, ml-mna.7, ml-mna.7.3, ml-mna.7.5, ml-mna.7.7, ml-mna.7.8, ml-mna.8, ml-afc.2, ml-afc.5.1, ml-muf, ml-40j.8, ml-40j.9, ml-40j.10, ml-y05.35.2.1, ml-y05.35.2.2, ml-40j.11, ml-e68, ml-40j.16, ml-y05.35.1.3, ml-40j.17, ml-bf6, ml-afc.5.7, ml-y05.35.4.9, ml-40j.19, ml-y05.35.2.5, ml-y05.35.2.4, ml-rre, ml-40j.20]
---

# Threat model

## Assets

| Asset | Why it is important |
|---|---|
| MQTT message content | Plant telemetry, setpoints, customer data. |
| Topic structure | It shows customers, sites and environments. |
| The broker connection | Its credentials and its network position inside the cluster. |
| User sessions | A stolen session gives the data of that user. |
| Pod and cluster | The pod is a foothold inside the cluster. |

## Attackers

| ID | Attacker | Capability |
|---|---|---|
| A1 | Anonymous internet user | Sends any HTTP or WebSocket request to the public host. |
| A2 | Authenticated user | Valid login. Sends any LiveView event with any parameters. Tries to see topics outside their role. |
| A3 | MQTT publisher | **Publishes any topic name and any payload.** Many real brokers allow anonymous publish, so anybody who reaches the broker is an A3. |
| A4 | Malicious website | The victim's browser has a valid session and visits the attacker's site (CSRF, cross-site WebSocket hijack, clickjacking). |
| A5 | Supply chain | A compromised Hex package, npm package, downloaded tool binary or base image. |

## Threats and controls

| # | Threat | Control (section) |
|---|---|---|
| T1 | A1 reads data without login | Deny by default. Every route and every LiveView needs a valid session ([routes](/features/routes.md)). |
| T2 | A1 brute-forces or floods login | Rate limits per client in the app ([web security](/features/web-security.md), "Request limits"): an IPv4 address, or an IPv6 /64 network. Residual risks: a source with a larger IPv6 prefix (/56, /48) has one bucket for each /64; all clients of one /64 share one bucket, also IPv4 clients that come through NAT64 (`64:ff9b::/96`, no test). The client IP is correct only if the reverse proxy obeys the "Reverse proxy contract" in [deployment](/architecture/deployment.md). A rate limit in the reverse proxy is recommended as an extra layer. |
| T3 | A2 sees topics outside their role | Server-side filtering of the tree, the counts, the history and the live updates. Pages share a built tree only when their full access and open nodes are the same. Deny wins over allow ([authorization](/features/authorization.md)). |
| T4 | **A2 sends a forged LiveView event** (for example, a forbidden topic name) | Authorization in `mount`, `handle_params` **and every** `handle_event` ([authorization](/features/authorization.md)). |
| T5 | **A3 stores XSS in a topic name or payload** | HEEx escaping, ban on `raw/1`, strict CSP ([web security](/features/web-security.md)). |
| T6 | A3 floods unique topics or big payloads (memory DoS) | Hard limits on topics, bytes, history and payload size. A maximum packet size in the MQTT client parser for MQTT 3.1.1 and 5.0. Copies of topics and payloads, so no slice keeps a full packet alive. Shared topic trees with a limit of 32 MiB and 256 results. A limit of counted sockets for each session, for each user and in total. Process heap limits, also for a socket above a socket limit ([resource safety](/architecture/resource-safety.md)). A WebSocket limit of 64 KiB for each frame and each message in fragments on `/live`, a connection limit, and no long-poll transport, so no large frame or long-poll body fills the memory ([web security](/features/web-security.md)). |
| T7 | **Atom table exhaustion** (crashes the VM) | No conversion of external data to atoms. CI checks ([resource safety](/architecture/resource-safety.md)). |
| T8 | A slow client makes its process mailbox grow | Batched updates, queue checks, a limit of 100 waiting messages at each LiveView event, a limit of counted sockets for each user, `max_heap_size` with binaries ([resource safety](/architecture/resource-safety.md)). |
| T9 | A4 does CSRF or cross-site WebSocket hijack | CSRF token, `check_origin`, SameSite cookie, read-only events ([web security](/features/web-security.md)). |
| T10 | A4 does clickjacking | `frame-ancestors 'none'` ([web security](/features/web-security.md)). |
| T11 | Session theft or fixation | `__Host-` cookie, HttpOnly, Secure, new token at login, a new login ends the earlier session of the same browser, idle and absolute timeouts, server-side store ([sessions](/features/sessions.md)). |
| T12 | An open socket outlives the session (logout, expiry) | Server closes the user's sockets; periodic re-check ([sessions](/features/sessions.md)). |
| T13 | OIDC attacks (code injection, token replay, mix-up) | PKCE S256, `state`, `nonce`, exact `iss`/`aud`/`azp` checks, algorithm allow-list, discovery `issuer` equal to the configured issuer, userinfo `sub` equal to the ID token `sub`. Each endpoint URL from discovery (including `jwks_uri`) is `https://`, else startup fails; the only exception is `insecure_http_issuer = true` and an `http://` issuer. All provider requests use TLS with certificate and host name checks. Deployment requirement: `groups_claim` names a claim that only the provider administrator can set, never a claim that the user can edit ([OIDC login](/features/oidc-login.md)). |
| T14 | SSRF into the cluster | No user-supplied hosts. Egress NetworkPolicy ([deployment](/architecture/deployment.md)). |
| T15 | Remote code execution through Erlang distribution | Distribution is off. No EPMD, no cookie, no remote shell ([deployment](/architecture/deployment.md)). |
| T16 | Pod compromise is used to move in the cluster | Non-root, read-only rootfs, no capabilities, no service-account token, egress NetworkPolicy ([deployment](/architecture/deployment.md)). |
| T17 | Secrets leak in logs or errors | Parameter filtering, no token or payload logging, generic error pages. `format_status/1` in `Broker`, `Store`, `Dispatcher`, `TopicTreeCache`, `Auth.Sessions` and `Auth.Flows`, a catch-all `handle_call` (reply `{:error, :unexpected_call}`, no stop), `handle_cast` and `handle_info` (drop, no stop, no log) in `Auth.Sessions` and `Auth.Flows`, the session token hashed in the client function (no raw token or `live_socket_id` in a call message; the `id_token` in a 0-arity function; the flow `state`, `nonce` and PKCE verifier are in the `put/1` call message but `format_status/1` reduces it to `{:put, :redacted}`, so none is in the crash report of `Flows`), a fixed atom as the exit reason of a caller whose call to `Auth.Flows` or `Auth.Sessions` fails (no argument of the call, also with no `LogFilter`), `MqttLens.LogFilter` for crash reports and crash lines (also of a `Task`, a plain process and an HTTP request, the process label of a terminate report, and the supervisor errors about an unexpected message), reduced disconnect reasons, and a log filter for MQTT client log events ([observability](/architecture/observability.md), [supervision tree](/architecture/supervision-tree.md)). |
| T18 | Supply chain (A5) | Few dependencies, `mix_audit`, `mix hex.audit`, `sobelow`, lockfile, pinned tool binaries, a pinned Hex and Rebar3 with SHA-512 in the image build ([supply chain](/architecture/supply-chain.md)). |
| T19 | A bug in the app's authorization | Defense in depth: the broker user can subscribe and cannot publish. The CONNECT has no Will message. This is a rule for every broker, not only the reference broker ([broker ingest](/features/broker-ingest.md)). The opt-in `anonymous = true` removes the subscribe-only control ([decision 0014](/decisions/0014-anonymous-broker-opt-in.md)). Then the app logs an `INSECURE:` warning at each startup. |
| T20 | Display spoofing (bidi overrides, control characters in topic names) | The UI shows control, bidi and invisible characters as visible escapes. The JSON view shows numbers with the characters of the source, and tells when a duplicate key hides a value ([web security](/features/web-security.md)). |

## Residual risks (we accept these)

- A user with a valid role can copy the data that the role allows.
- The OIDC provider (and the IdP behind it) is trusted. MFA is enforced there, not in this app.
- A provider with no `end_session_endpoint` gets local logout only. The provider session stays
  active after logout from mqtt-lens ([OIDC login](/features/oidc-login.md)).
- `insecure_http_issuer = true` (test and development only) removes TLS from OIDC traffic (T13).
  Controls: default `false`, an `INSECURE:` warning at each startup, the BETA notice. Follow-up
  ml-627.1 removes the exception before M8 passes ([OIDC login](/features/oidc-login.md)).
  With the same key, the app also accepts an `http://localhost` or `http://127.0.0.1` redirect
  URI for the `make integration` login test (owner decision 2026-12-09). Each other `http://`
  redirect URI stops startup. The `__Host-` cookies stay `Secure`. ml-627.1 removes this
  exception too.
- A broker that cannot deny publish for one user removes the T19 control. The deployment owner
  accepts this risk ([broker ingest](/features/broker-ingest.md)).
- `anonymous = true` in `[broker]` removes the T19 subscribe-only control: the app has no
  broker user of its own, and each anonymous client has the same rights. Each client that
  reaches the broker can also connect with the `client_id` of the app. Then the broker
  disconnects the app (client ID takeover). An A3 can keep the ingest down with a reconnect
  loop (availability). Controls: default `false`; `username` or an `mqtt_password` entry
  together with `anonymous = true` stops startup; one `INSECURE:` warning (log event `broker_anonymous`,
  level `:warning`) at each startup; no default config sets `anonymous = true` (the one
  documentation example, in the chart README, has a risk text and `tls = true`). Recommended:
  the broker denies publish for all anonymous clients (a partial T19 control), the broker
  denies subscribe to `$SYS/#` for all anonymous clients, and the deployment sets a
  `client_id` that is not easy to guess. This last control is weak: the `client_id` is not a
  secret (it is in the ConfigMap), and some brokers show client IDs in `$SYS` connect events.
  It helps only if the broker does not show client IDs to anonymous clients. The deployment
  owner accepts this risk in writing ([broker ingest](/features/broker-ingest.md), "Anonymous
  broker access (opt-in)", [decision 0014](/decisions/0014-anonymous-broker-opt-in.md)).
- One replica: a pod restart ends all sessions and clears all history.
- The release start scripts need `/bin/sh`, so the image is not shell-free ([deployment](/architecture/deployment.md)).
- LiveView's client patches the DOM with HTML from the server. So we cannot use
  Trusted Types `'none'` as a second XSS barrier. Server-side escaping is the main control ([web security](/features/web-security.md)).

## Publish (after the beta)

Publish is not in the MVP or the beta. Before any publish code, publish gets its own
threat-model pass. That pass covers at least: a forged publish event (A2), publish outside the
role, retained-message and QoS abuse, payload size and rate, the audit log, and the second
broker user and its ACL ([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).

# Citations

1. [Architecture overview](/architecture/overview.md)
2. [Web security](/features/web-security.md)
