---
type: architecture
title: Threat model
description: Assets, attackers, threats T1-T20, planned publish threats T21-T28, controls and accepted residual risks.
status: draft
tags: [security, threat-model]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §2
x-mqttlens-beads: [ml-6rc.1, ml-mna.1, ml-mna.7, ml-mna.7.3, ml-mna.7.5, ml-mna.7.7, ml-mna.7.8, ml-mna.8, ml-afc.2, ml-afc.5.1, ml-muf, ml-40j.8, ml-40j.9, ml-40j.10, ml-y05.35.2.1, ml-y05.35.2.2, ml-40j.11, ml-e68, ml-40j.16, ml-y05.35.1.3, ml-40j.17, ml-bf6, ml-afc.5.7, ml-y05.35.4.9, ml-40j.19, ml-y05.35.2.5, ml-y05.35.2.4, ml-rre, ml-40j.20, ml-orl, ml-orl.1, ml-orl.2, ml-orl.4, ml-orl.15, ml-orl.3, ml-orl.16, ml-orl.6, ml-orl.5, ml-orl.17, ml-orl.7, ml-orl.18]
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
| T9 | A4 does CSRF or cross-site WebSocket hijack | CSRF token, `check_origin`, SameSite cookie, read-only events ([web security](/features/web-security.md)). The planned send function changes this: see "Publish". |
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

## Publish (planned; parts are in the code)

The app cannot send messages now. The threats and the controls in this section are for the
planned send function ([publish](/features/publish.md),
[decision 0016](/decisions/0016-publish-opt-in.md)). Only the controls with the mark "as built"
are in the code: the separate permission type `PublishScope` (ml-orl.2), the audit writer with
the parameter filter key `payload` (ml-orl.4), the `[publish]` startup checks with the stop
(ml-orl.3), the send connection (ml-orl.5), and the permission, `session_ref` and send window in
the session (ml-orl.6), and the one send function with its checks and limits
`MqttLens.Publish` (ml-orl.7). No page calls `MqttLens.Publish` yet: the page of sending is not
built. A release does not
start with `publish.enabled = true`. This
is the threat pass that decision 0013 asks for. The owner approved this section on 2026-12-29.
The approval is for this section only, not for the other sections of the threat model.

New asset: the devices and systems that act on a message from the broker. A wrong message can
change a physical state. This is more serious than the read of a message.

Two terms: with **option A** the send connection is anonymous, and the broker cannot limit the
app. With **option B** the send connection has its own broker user with a narrow publish ACL.

### Changed threats

| # | What changes | Control |
|---|---|---|
| T1 | A user with no login must not send. | No HTTP route sends. Sending needs a LiveView event of a valid session, and the app reads the session again at each send. |
| T4 | A forged event can now change the state of a device, not only read data. | Allow-list of events and keys. All checks run on the server at `prepare_publish` and again at `confirm_publish`. QoS and retain are not parameters. |
| T5 | A script in the page of a sender could send messages as this user. | The controls of T5 do not change (escaping, CSP). The confirmation step is **not** a control against a script in the page. The two topic lists and the limits make the effect smaller. The send window does **not**: with an active session at the provider, a script can open a new window with no action of the user. |
| T8 | A page keeps a draft, and an event can have 16 KiB. | One draft for each page, 60 s, at most 16 KiB. The limits of T8 also apply. |
| T9 | The control "read-only events" is not true with sending. A cross-site failure can send a message. | The session cookie, the CSRF token in the socket connect and the exact `check_origin` list are now the main controls. Each one has a test for the send events. Query parameters never fill the form. |
| T10 | Clickjacking could give a click on `Send`. | `frame-ancestors 'none'` does not change. The confirmation needs two clicks and a random draft ID. |
| T11, T12 | A stolen session can send. | A logout or a deleted session stops sending at once. The send window (15 minutes after the login) helps only when the thief has the session cookie of the app and not the session at the provider. `session_ref` in the audit line shows which session sent. (As built: `session_ref` and the window in the session.) |
| T13 | A false group claim gives a permission to send. | The start stops with sending on and `insecure_http_issuer = true`. The deployment requirement for `groups_claim` does not change. |
| T16 | With option B, the pod has a credential that can send. | The credential is a secret file, and the connection must use TLS (T28). The broker ACL limits it to the allowed topics. |
| T17 | A payload can have a secret, and the audit line needs data about it. | No payload in a log. A keyed hash over the `send_id` and the payload in place of a plain hash, so that two equal payloads have different values. The `payload` key is in the parameter filter. (As built: the hash in the audit writer and the filter key.) |
| T19 | A fault in the authorization of the app can now send a message. | Option B: the broker ACL is the second control. Option A: **no control outside the app**. In the app: a separate permission type with its own seal check (as built), the `allowed_topics` list in a second process (as built), and no send function in the read code (as built). |
| T20 | A user can confirm a topic or a payload that looks like a different one. | The confirmation shows the values of the server with the escape rule for topic names, also for the payload. Line feeds, tabs and spaces at the start or the end are visible. A topic with a control or invisible character is refused. The topic must be in the two lists. |

### New threats

| # | Threat | Control |
|---|---|---|
| T21 | A2 sends to a topic outside the permission. | A `publish` filter of a role, no `deny` match and the `allowed_topics` list of the deployment must all permit it. No `#` in a filter. If one role is not valid, no user can send. (As built: the role part, in `PublishScope`, kept in the session; and `allowed_topics` with a check of the topic name in the send process. The one function that does all checks, `Publish.confirm/3`, is built. No page calls it.) |
| T22 | A user denies a send, or a send has no record. | Each line has the `sub` and the `session_ref`. `publish_start` before the send and `publish_result` after it. No audit line, no send. The lines do not use the `Logger`. A user cannot make a false line, because the line is JSON with escapes. (As built: the writer, `session_ref` in the session and in `login_success`, and the send function that writes the lines for each refusal and each send, with no send without `publish_start`.) |
| T23 | A message goes out two times or late (double click, reconnect, waiting request, error of the MQTT client, data in the socket, message that the broker keeps). | One draft for one send, removed before the checks. A new page has no draft. QoS 0. No send queue, a deadline of 2 s, no reconnect function of the MQTT library. After the call of the client, each result that is not `ok` is `unknown`, so the page does not tell the user to send again. Short socket timeouts, and with MQTT 5 an expiry of 5 s. A part of the risk of late delivery stays (see below). (As built: the part of the send connection, and the draft with its ID and its 60 s. The removal of the draft before the checks is the work of the page, which is not built. A guard process also kills the client when the send process is killed.) |
| T24 | A user who lost the role continues to send. | The send window after the login, and a new login that reads the groups again. This works also with an active session at the provider, if the provider reads the current groups at each login. It is a control for old groups only. Option: `require_fresh_login`, with `max_age` in the request and a check of `auth_time` on the server. The operator can turn sending off and restart. (As built: the window, `max_age` and the `auth_time` check. The send function checks the window; the send events are not built. The window can end up to 5 s later.) |
| T25 | A2 floods a device or the broker with messages. | A limit for each user, a limit for the full app and a payload limit. If the limit process does not run, the app does not send. (As built: `Publish.Limits`, the payload limit in the send function, and no send without an answer of the limits.) |
| T26 | A message has a permanent effect in the broker (retained message, Will message). | Retain is always `false`, and the connection has no Will message. (As built: the send connection.) |
| T27 | Sending is on by mistake, or the operator thinks that a limit exists that does not. | Default off. Separate settings for sending and for sending on an anonymous connection. Each wrong combination stops the start. An `INSECURE:` warning at each start with option A. During the implementation, a stop in the code keeps sending off in each release. |
| T28 | A person on the network path between the app and the broker reads the password of the second broker user, or reads or changes a message. With the password, the person sends with no login, no limit and no audit line. | Option B: `broker.tls = false` stops the start. Option A has no password. Without TLS it starts, and the `INSECURE:` warning names the missing encryption. (As built: the startup check, and one source of the TLS options for the two connections.) |

### Residual risks of publish

- **Option A: the app is the only control.** The broker accepts each message that the app sends,
  to each topic. If the permission check of the app has a fault, or if an attacker controls the
  pod, no other control stands between the attacker and the devices. `allowed_topics` is a
  second check, but it is in the same app. It is not a replacement for a broker ACL.
- **Option A: the broker does not know the app.** Each client that can connect to an anonymous
  broker can possibly send, with no login and no audit line of this app. Thus the audit log shows
  only what users sent through mqtt-lens. It does not prove who caused a state of a device.
- **Option A: availability.** A different client can use the client ID of the send connection. Then
  sending stops. The app sends nothing late after the reconnect.
- **Option A without TLS.** A person on the network path can read each message and change it. The
  device then gets a different payload than the audit log shows.
- **Late delivery.** The app starts no send after the deadline. After that, the app has only a
  partial control. The operating system can send the data again for some seconds, and a proxy can
  keep it longer. The broker can keep a message for a device that is not connected. With MQTT 5
  the message expires after 5 s in the broker. MQTT 3.1.1 has no expiry, so the device can act
  much later. A slow browser connection can delay the confirmation up to 60 s after the draft.
  The text of the result says that a device can get the message late.
- **The send window is no proof that the user is present.** By default, a new login can have no
  question for the user. A script in the page or a person at an open browser can then send for as
  long as the session at the provider is active. `require_fresh_login = true` makes this smaller.
  It does not stop a script while the window is open.
- The app makes a path from the internet to the broker for each user with a `publish` role. The
  risk is the sum of the login, the provider, the session and the device of the user.
- The app does not check the content of a payload. A permitted user can send a bad value to a
  permitted topic. Only the receiver can check the value.
- A user who lost the role can send until the send window closes (at most 15 minutes by default,
  60 minutes at the maximum). If the provider gives the old groups at a new login, the time is as
  long as the provider keeps them.
- An audit line that standard output accepted can still be lost in the log system of the
  deployment. The app cannot see this.
- The result of a send can be unknown. A QoS 0 send has no proof of delivery.
- The deployment owner accepts the risks of option A in writing, with the list of the allowed
  topics. The recommendation is option B for each topic on which a real device acts.

### Abuse cases

Each case is a test of the implementation. The MQTT client must get no send call, except where
the case says something different.

1. A user with only read roles sends `prepare_publish` and `confirm_publish`.
2. A sender sends to a topic that only the role permits, only the deployment permits, or a `deny`
   filter matches.
3. A topic has `+`, `#`, a `$` at the start, a control character or an invisible character.
4. An event has the key `qos`, `retain` or `client_id`.
5. `confirm_publish` has the ID of a different page, a used ID, an old ID or no ID.
6. Two `confirm_publish` events come at the same time: the client gets one send call.
7. The session is deleted, or the send window closes, between the two events.
8. The page connects again after `prepare_publish`.
9. The socket has a wrong origin, no session or no CSRF token.
10. The send connection is down, or the MQTT client does not answer: the app starts no send after
    the deadline or after the reconnect.
11. Standard output does not accept the audit line.
12. A topic, a payload or a `sub` has a line break and JSON text: the audit log has no false
    line. (A permitted send goes out.)
13. A user goes above the limit: the other users can send, and the log does not fill.
14. A crash of the page or of the send process during a send: no log has the payload, and nothing
    goes out after the restart.
15. The MQTT client gives an error, or it stops during a send: the result is `unknown`, and the
    client gets no second call.
16. The network stops between the app and the broker, the user sends, and the network opens again
    after 15 s: the broker gets no message.
17. A `Scope` has a publish closure, or a `PublishScope` has a read closure: the first shows
    nothing, the second permits nothing.
18. Many events come at the same time with an empty bucket: no send goes above the limit.
19. A user who lost the group logs in again with an active session at the provider: no permission.
20. With `require_fresh_login = true`, `auth_time` is old, missing, not an integer or in the
    future: the send window is closed.
21. The payload has spaces at the end, a line feed or a variation selector: the confirmation shows
    a mark for each one. (A permitted send goes out.)

### Checks before sending is on

There are two gates.

- **Gate 1, in the code.** A stop keeps sending off in each release
  ([publish](/features/publish.md), P2.7; as built, ml-orl.3). It goes away only when points 1 to 3, 11 and 12 pass
  and the security review of the code and the M8 security review (ml-627) have no open important
  finding.
- **Gate 2, for each deployment.** Sending stays off in a public deployment until points 4 to 10
  pass for the release and for this deployment. The operator does the points that need a send in
  a deployment with no public route.

The points:

1. The owner approved [publish](/features/publish.md) and this section.
2. Each abuse case has a test, and the tests pass.
3. A code review shows that one function does all checks, that only one module calls the send
   function of the MQTT library, and that the read code cannot call it.
4. Each combination of P2.3 stops the start of the release image, not only of a unit test.
5. The controls of T9 and T10 work through the real reverse proxy: origin, CSRF token, cookie
   attributes and headers.
6. `insecure_http_issuer` is not in the config (ml-627.1).
7. The audit lines get to the log storage of the deployment, and the senders cannot change them.
8. A user who is removed from the group at the provider cannot send after the send window and
   gets no permission at the next login. Do this test with a user whose session at the provider is
   still active, and who gets no password question.
9. The steps to turn sending off are written and tested.
10. Option A: the risk acceptance in writing exists, and `allowed_topics` agrees with its list.
    Option B: the broker refuses a send to a topic outside the ACL, and a subscribe, for the
    second user, and the connection uses TLS.
11. The release image does not start with `publish.enabled = true` while the stop is in the code,
    and it has no way past the stop. The way past the stop is only in a test build. (As built,
    ml-orl.3: `scripts/ci/image-check.sh` checks the image. The stop is no control against a
    person who can set flags of the Erlang VM.)
12. The operator text is complete: the risk of option A, the missing TLS, the late delivery and
    the steps to turn sending off.

# Citations

1. [Architecture overview](/architecture/overview.md)
2. [Web security](/features/web-security.md)
3. [Send payloads (publish)](/features/publish.md)
4. [Sending payloads as an explicit opt-in](/decisions/0016-publish-opt-in.md)
