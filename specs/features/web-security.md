---
type: feature
title: Web security
description: Response headers, rendering of untrusted content, cross-site protection, request limits and errors.
status: draft
tags: [web-security, csp, xss]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-28T10:41:15Z
x-mqttlens-source: docs/DESIGN.md §6
x-mqttlens-beads: [ml-6rc.1, ml-afc.2.1, ml-afc.12, ml-afc.1, ml-66o, ml-66o.1, ml-afc.12.2, ml-dek, ml-dek.1, ml-dek.6, ml-afc.11, ml-sma, ml-40j.9, ml-40j.10, ml-y05.35.2.1, ml-40j.11, ml-40j.16, ml-y05.35.1.5, ml-40j.17, ml-mzu, ml-bf6, ml-40j.19, ml-y05.35.2.5, ml-y05.35.2.4, ml-40j.20, ml-v86, ml-40j.21]
---

# Web security

## Response headers (all responses)

```
Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self';
  img-src 'self' data:; connect-src 'self' wss://<host>; font-src 'self';
  base-uri 'none'; form-action 'self' <issuer-origin>; frame-ancestors 'none'
Strict-Transport-Security: max-age=63072000; includeSubDomains
X-Content-Type-Options: nosniff
Referrer-Policy: no-referrer
Cross-Origin-Opener-Policy: same-origin
Cross-Origin-Resource-Policy: same-origin
Permissions-Policy: camera=(), microphone=(), geolocation=()
Cache-Control: no-store            (HTML)
Cache-Control: public, max-age=31536000, immutable   (digested assets only)
```

- No inline scripts and no inline `<style>`. Templates do not use the `style` attribute.
  (A browser test checks that the console has no CSP violations. It is a Playwright test in
  M6, owner decision 2026-12-12, D4; see [tests](/architecture/testing.md).)
- `<issuer-origin>` is the origin of the configured OIDC `issuer`
  ([OIDC login](/features/oidc-login.md)): the scheme, the host and the port. The port is in the
  origin when it is not the default port of the scheme (for example `http://<host>:8080`). It is
  the same value as `issuer_origin` in `MqttLens.Config`. It is not a fixed provider name. If
  discovery gives an `authorization_endpoint` or an `end_session_endpoint` on another origin,
  the app adds that origin (scheme, host and port) to `form-action` too.
  The app makes this list at startup from the checked discovery document.
- The scheme of `<issuer-origin>` is the scheme of the issuer. It can be `http` only when
  `insecure_http_issuer = true` (see "Test and development exception: http issuer" in
  [OIDC login](/features/oidc-login.md)). The same rule applies to the origins from discovery:
  the app adds an `http://` origin only when `insecure_http_issuer = true`. When the key is
  `false`, `form-action` has no `http://` origin.
- As built (ml-afc.1, PR #81): `MqttLensWeb.Plugs.SecurityHeaders` puts `'self'` and the one
  value of the app env key `:oidc_origin` in `form-action`. This value is `issuer_origin` of
  `MqttLens.Config` (an `http://` origin only when `insecure_http_issuer = true`). The origins of
  `authorization_endpoint` and `end_session_endpoint` from discovery are not in `form-action`
  in that change.
- As built later (ml-afc.3, ml-afc.4): when the provider worker is ready, `form-action` has the
  origins of the checked discovery document. Until then it has the `:oidc_origin` value.
  `MqttLens.Config.Oidc.check_origin/2` adds the loopback origin of "Cross-site protection".
- `put_secure_browser_headers/2` with these values in the router pipeline.
  `OpsEndpoint` sends no HTML.

## Rendering untrusted content (T5, T20)

Topic names and payloads come from A3. They are hostile input.

- All output goes through HEEx, which escapes by default.
- **`raw/1`, `Phoenix.HTML.raw`, `{:safe, _}` and `phx-no-format` with external data are banned.**
  A custom Credo check and a CI grep fail the build if they appear.
- No `phx-hook` reads payload data into `innerHTML`. Hooks get data only through
  `textContent` (a review rule; the MVP plans no hooks that display data).
- JSON view: decode with the built-in `JSON` module (string keys), then make the pretty form
  with the layout and the string escapes of `Jason`, at most 64 KiB of it ("JSON view: memory
  limit"), then render as escaped text in `<pre>`. A number shows with the characters of the
  source, and a duplicate key gives a notice ("JSON view: duplicate keys and numbers").
- No auto-links, no Markdown, no images from payloads.
- Binary payloads (not valid UTF-8) show as hex only.
- Control characters (C0, DEL, C1) and bidi or invisible characters are shown as visible
  escapes like `⟨U+202E⟩` by `MqttLens.Display.sanitize`, before HEEx escaping. The set is in
  "Escape rule and cut rule".
- Display limit 64 KiB per payload. Bigger payloads are cut, with the original size shown.

### Escape rule and cut rule (owner decision 2026-12-12, D1, ml-dek.1)

The escape is `⟨U+XXXX⟩`: the code point in 4 or more upper-case hex digits. A byte that is
not part of a UTF-8 code point shows as `⟨0xXX⟩`. The invisible set is each code point with the
Unicode property Default_Ignorable_Code_Point (Unicode 18.0.0; ml-mzu, it extends D1): U+00AD,
U+034F, U+061C, U+115F–U+1160, U+17B4–U+17B5, U+180B–U+180F, U+200B–U+200F, U+202A–U+202E,
U+2060–U+206F, U+3164, U+FE00–U+FE0F, U+FEFF, U+FFA0, U+FFF0–U+FFF8, U+1BCA0–U+1BCA3,
U+1D173–U+1D17A, U+E0000–U+E0FFF. The list also has code points with no character yet. The
escape set
is different for topic names and for payload views:

| Character | Topic names | Payload views (text and JSON) |
|---|---|---|
| LF (U+000A), TAB (U+0009) | Escape | Keep as is |
| All other C0 (U+0000–U+001F), also CR (U+000D) | Escape | Escape |
| DEL (U+007F) | Escape | Escape |
| C1 (U+0080–U+009F) | Escape | Escape |
| Variation selectors U+FE00–U+FE0F | Escape | Keep as is |
| All other code points of the invisible set | Escape | Escape |
| All other characters | Keep as is | Keep as is |

- Reason for LF and TAB in payload views: the JSON view is pretty-printed, and text payloads
  can have more than one line. If the app escaped LF, each line break would show as
  `⟨U+000A⟩`. A `<pre>` element shows LF and TAB as white space only, so they cannot hide or
  reorder text.
- Reason for the escape of LF and TAB in topic names: a topic name is one line in the tree and
  in the detail. A line break or a tab in a topic name can make two topics look the same.
- CR is escaped in payload views too. CR can move the text position in some views and hide
  text.
- Reason for the variation selectors in payload views: they are part of usual emoji text. In
  a topic name they show as an escape, so an emoji with U+FE0F shows `⟨U+FE0F⟩` after it.
- All views of the topics page use this rule. Only the display changes: the filter and the
  topic that the server uses do not change.
- The hex view shows only the characters `0`–`9`, `a`–`f`, space and LF. It needs no escape.

The 64 KiB display cut:

- The cut of the text view and of the JSON view is at a UTF-8 code point boundary. The cut
  never splits a code point. Thus the shown text is always valid UTF-8, and at most
  65 536 bytes of payload data.
- The `Store` cuts a payload at `max_payload_bytes` ([resource safety](/architecture/resource-safety.md))
  at a byte position, so a `Store`-cut payload (`truncated: true`) can end in an incomplete
  UTF-8 sequence. Such a payload counts as text when all bytes before the incomplete last
  sequence are valid UTF-8. Display removes the incomplete last sequence. All other payloads
  that are not valid UTF-8 show as hex only.
- The result of the cut tells the original size and that a cut occurred.

### JSON view: duplicate keys and numbers (as built, ml-y05.35.2.4, PR #181)

- When an object at any level has a duplicate key, the view shows one entry for the key, with
  the first value of the source. Keys are compared after the decode of the escapes, so `"a"`
  and `"\u0061"` are the same key.
- The result of `Display.json` then has `duplicate_keys: true`, also when the duplicate is
  behind the display cut. A result with no duplicate has no such key. An error result has none.
- The detail panel then shows this notice in the JSON view, with the id
  `detail-duplicate-keys` and the style of the other notices: `The JSON has a duplicate key.
  This view shows only one of its values. The text view shows all.` The notice has no part of
  the payload. The text view and the hex view do not show it.
- A number shows with the characters of the source (for example `1e-999`, `1.0`, `1E5`, `-0`,
  `0.10`, or an integer with 20 digits). `1e400` is valid JSON, so the view shows it. A string
  or a key that looks like a number stays a string.
- The key sequence of the view is the sequence of the decoded object, not of the source.

### JSON view: memory limit (as built, ml-v86, PR #183)

The pretty form of a deep value can be much bigger than its source, because the indentation of
each line grows with the depth.

- `Display.json` decodes the full source first. Thus a JSON fault or a duplicate key behind the
  display cut still counts.
- It then makes the pretty form in steps and stops after the first step over 65 536 bytes. It
  never makes the full form of a longer value.
- The layout is the pretty layout of `Jason`: two spaces for each level, `: ` after a key, and
  `[]` and `{}` for an empty array or object. Keys and values have the escapes of `Jason`.
- The result has `cut: true` only when the full pretty form has more than 65 536 bytes. The cut
  is at a code point boundary and comes before `sanitize`.
- Each permitted source works in a process with a heap limit of 32 MiB, which counts binaries
  too. A test checks this (`test/mqtt_lens/display_json_memory_test.exs`). The page has a limit
  of 64 MiB ([resource safety](/architecture/resource-safety.md), "Process limits").

Trusted Types: LiveView's client applies server HTML with DOM patching, so
`trusted-types 'none'` would break the app. Server-side escaping is the main control. The CSP
blocks inline and third-party scripts, so an injection that gets through cannot run a script
that is not on our origin.

### As built (ml-dek.1, PR #110, and ml-sma, PR #121)

`MqttLens.Display` is a pure module. It returns plain binaries, never HTML-safe data.

- `sanitize` shows a byte that is not part of a UTF-8 code point as `⟨0xXX⟩`.
- The JSON view does not decode a payload that the `Store` cut or that is over 64 KiB. It also
  does not decode more than 64 nested levels. The page then shows a fixed error text.
- Pretty-printed JSON that is over 64 KiB is cut at a code point boundary. The output stops at
  64 KiB, and the full pretty form is not made ("JSON view: memory limit").
- The hex view shows at most the first 64 KiB of the payload, 16 bytes in each line.

## Cross-site protection (T9)

- `protect_from_forgery` on all browser routes. `DELETE /auth/logout` needs the CSRF token.
- LiveView socket: `check_origin: ["https://<host>"]` (exact). The CSRF token is in the
  connect parameters (Phoenix default). The session comes only from `connect_info`.
- Test exception for `check_origin` (owner decisions 2026-12-09, ml-afc.2.1, narrowed by D2 in
  ml-afc.12). The same rule as the redirect URI exception in
  [OIDC login](/features/oidc-login.md) ("Test exception: http://localhost redirect URI")
  applies:
  - The `check_origin` list in the config file stays `https://` only. A value that is not an
    exact `https://` origin stops startup ([deployment](/architecture/deployment.md)).
  - The app adds one `http://` origin only when `insecure_http_issuer = true` **and** the app
    redirect URI is `http://localhost:<port>/auth/callback` or
    `http://127.0.0.1:<port>/auth/callback`. The added origin is the exact origin (scheme,
    host and port) of this redirect URI, for example `http://localhost:4000`. The app does not
    add the other loopback host: the `__Host-` cookie is host-only, so the other host cannot
    have a session.
  - When the key is `false`, or the redirect URI is `https://`, the list is only the checked
    list from the config file.
  - The host is exact. No other loopback form (for example `[::1]` or `127.0.0.2`), no
    wildcards, no other `http://` origin. The socket refuses each other origin (fail closed).
  - Follow-up ml-627.1 removes this exception together with `insecure_http_issuer`, before the
    M8 security review passes.
- The session cookie is SameSite=Lax.
- No CORS headers.

## Request limits

| Limit | Value |
|---|---|
| `/auth/*` per client (IPv4 address, or IPv6 /64 network) | 10 per minute, burst 5 |
| LiveView events per socket | 20 per second (excess events ignored, then disconnect after 10 s of excess) |
| Waiting messages of one LiveView at an event | 100 (above it, the LiveView stops and the event does not run) |
| LiveView sockets per session | 4 |
| LiveView sockets per user (`sub`), over all sessions | 2 x the limit per session, so 8 |
| LiveView sockets in total | 200 |
| WebSocket frame size | 64 KiB (`max_frame_size` in the `websocket` options of the `/live` socket). The limit is 65 536 bytes for the full frame on the wire (header, mask key and payload), as Bandit counts it. A larger frame closes the socket with code 1009. |
| WebSocket message in fragments | 65 536 bytes (`max_fragmented_message_size`, public endpoint). A larger message closes the socket with code 1009. |
| Connections of the public endpoint | 2 acceptors x 400 = 800 (ThousandIsland `num_acceptors` and `num_connections`) |
| `/live` upgrade | A valid session and CSRF token, else 403 ([sessions](/features/sessions.md), "Socket lifetime") |
| `/live` transport | WebSocket only. Long-poll is off: the `/live` socket has no `longpoll` option, and the client has no long-poll fallback. A request to `/live/longpoll` gets no long-poll session. |
| Request body | 16 KiB (`Plug.Parsers` `length`) |
| Event parameter length | 1 024 bytes |

The `/auth/*` rate limit is part of M4 (owner decision 2026-12-09, D9, task ml-afc.11).

### As built (ml-40j.9, PR #137: `/live` session check and connection limits)

- The `/live` socket is `MqttLensWeb.LiveSocket`. The session check and the browser behaviour
  are in [sessions](/features/sessions.md), "Socket lifetime".
- The two endpoint limits are in `config/config.exs`, key `http` of the public endpoint. They
  are not keys of `mqtt-lens.toml`.
- Fragments: without the option, Bandit accepts 8 MB for each socket. The limit makes a
  message in fragments as large as one frame at most. Phoenix does not accept this option in
  the `websocket` options of a socket.
- Connections: ThousandIsland counts `num_connections` for each acceptor. Thus one acceptor
  (400) has room for all 200 LiveView sockets and for HTTP requests. The memory reason is in
  the config file: a socket with one message and one frame at the limits uses about 260 KB,
  so 800 use about 210 MB. With the VM and two times the byte budget of the store (512 MiB)
  this is below the pod memory limit of 1 GiB.
- The ops endpoint (port 9090) is a different server. These limits do not apply to it.

### As built (ml-afc.11, PR #115: the `/auth/*` limit)

- The limit is the first router pipeline of all `/auth/*` routes, also
  `GET /auth/logged-out` and `DELETE /auth/logout`. All routes use one bucket for each
  client. A client is (ml-bf6) the full address for IPv4, also for an IPv4-mapped IPv6 address,
  and the /64 network for IPv6, compared by the address bits. Client IP selection does not
  change. A refused request reads no session and changes no state.
- `MqttLens.RateLimit` uses `hammer` 7.6.1 (ETS, token bucket). Each request is
  `hit({:auth, client}, 1, 30, 6)`: 10 per minute, burst 5. An idle bucket goes after 5 min.
- A refused request gets 429 with the text `Too many requests.`, the security headers and no
  cookie. The app logs `rate_limited` with the full client IP for each refused request.
- When `MqttLens.RateLimit` does not run, `/auth/*` gives an error (fail closed).

### LiveView limits: what the user sees (owner decision 2026-12-12, D3, ml-dek.6)

- Socket limits. When a connected socket is above a limit (the fifth socket of one session,
  the ninth socket of one user over all sessions, or socket 201 in total), the LiveView mounts
  and shows only this fixed text:
  `Too many open tabs. Close a tab and reload.` The text contains no user data and no config
  value.
  - The LiveView does not subscribe to the `Dispatcher`. It reads no `Store` data.
  - No redirect. A redirect to `/` loops, because the next mount is above the limit too.
  - No new route.
  - The static render (not connected) does not count as a socket.
  - When a socket of the session closes, a new socket of the session can mount.
- Event limit. The events above 20 in one second do not reach `handle_event`. When the excess
  continues for 10 s, the app logs `rate_limited` with `sub`
  ([observability](/architecture/observability.md)) and stops the LiveView process. The log has
  no event parameter value. The LiveView client then reconnects as normal.
- The `live_session` `on_mount` list does not change ([routes](/features/routes.md)).
  `MqttLensWeb.Auth.on_mount` does the limit check after the session check, only for a
  connected socket.

As built (ml-dek.6, PR #113): `MqttLensWeb.LiveLimits`.

- A socket takes one slot of its session, one slot of its user (ml-y05.35.2.5, PR #180) and
  one slot of the total, in this sequence, in a unique `Registry`. So sockets that mount at the
  same time cannot go above a limit. A committed test covers this for the limit of the user
  (`test/mqtt_lens_web/live_limits_user_test.exs`). A socket that finds one limit full gives
  back the slots that it has. The `Registry` frees the slots when the LiveView process stops.
- The user is the `sub`, compared exactly. The limit of the user does not add the `sub` to a
  log line or a metric.
- A socket above a limit is not counted. It has the same heap limit as a counted socket
  ([resource safety](/architecture/resource-safety.md)). It ignores all events, and it has the event limit
  too. The app writes no log line for it.
- The event window is 1 000 ms. An ignored event reaches no later hook and no `handle_event`,
  so it writes no `authz_denied` line.
- After 10 s of windows with excess, the LiveView stops with `{:shutdown, :rate_limited}` and
  logs `rate_limited` with `sub` at level `:warning`.
- LiveView runs no socket hook for the events of a `LiveComponent`. The app has none today.
- The values are in `config :mqtt_lens, MqttLensWeb.LiveLimits` (`events_per_second`,
  `excess_disconnect_ms`, `sockets_per_session`, `sockets_per_user`, `sockets_total`,
  `clock`). They are read at run time.
- With no `sockets_per_user` key, the limit of a user is 2 x `sockets_per_session` (the value
  in use), so 8 by default. An explicit value wins. The key is not a setting of
  `mqtt-lens.toml`.
- As built (ml-y05.35.2.1, PR #140): before each event, also an ignored one, the hook reads the
  length of the mailbox. With more than 100 waiting messages the LiveView stops with
  `{:shutdown, :rate_limited}` and logs `rate_limited` with `sub` and `limit=live_events`. The
  event does not run. This limit is a constant, not a config value. The reason of the number
  is in [resource safety](/architecture/resource-safety.md), "Limit of the waiting events".

The client IP comes from `X-Forwarded-For` **only** when the TCP peer is in the configured
trusted proxy CIDRs. Otherwise the TCP peer address is used. The rule is the same for each
reverse proxy that appends the TCP peer address to `X-Forwarded-For`. The app has no rule for
one specific proxy product.

Client IP selection (T2, ml-afc.12.2):

1. If the TCP peer is not in `trusted_proxies`, the client IP is the TCP peer address. The app
   does not read a forwarding header.
2. If the TCP peer is in `trusted_proxies`, the app reads `X-Forwarded-For` only. If the
   request has more than one `X-Forwarded-For` header, the app joins their values in order.
   The app reads the entries from right to left. The client IP is the first entry (from the
   right) that is not in `trusted_proxies`.
3. If all entries are in `trusted_proxies`, the client IP is the leftmost entry.
4. If `X-Forwarded-For` is missing, or the entry that step 2 or 3 selects is not a valid IP
   address, the client IP is the TCP peer address.
5. The app ignores `Forwarded`, `X-Real-IP`, `X-Client-IP` and all other forwarding headers,
   from all peers.
6. Only the CIDRs in `trusted_proxies` are proxies. Loopback and private ranges (for example
   `127.0.0.0/8`, `10.0.0.0/8`, `fc00::/7`) are not proxies by default. With
   `trusted_proxies = []`, the app never reads `X-Forwarded-For`, also for a peer on
   `127.0.0.1`.

Reason: a proxy appends the address of its TCP peer at the right end of `X-Forwarded-For`. The
entries to the left of it come from the client, and the client can set them to any value. If
the app took the leftmost entry, each client could select its IP, avoid the per-IP limit, and
fill `Auth.Flows` (A1).

An implementation can use a library (for example `remote_ip`) only if the configuration gives
this rule exactly. The library defaults are not sufficient: `remote_ip` 1.x reads more headers
than `X-Forwarded-For` and treats reserved ranges as proxies. ml-afc.11 must check the library
behavior with the tests below.

As built (ml-afc.11, PR #115): the app does not use `remote_ip`, because it cannot follow this
rule. The rule is in `MqttLensWeb.ClientIp` (no dependency).

- An IPv4-mapped IPv6 address (`::ffff:a.b.c.d`) counts as the IPv4 address, for the peer and
  for an entry. Reason: the endpoint listens on `::`.
- An entry is an IP address only when `:inet.parse_strict_address/1` accepts it (after spaces
  and tabs are removed). A port, brackets, an empty entry or bytes that are not UTF-8 give the
  TCP peer address.

Tests (ml-afc.11):

- TCP peer `127.0.0.1`, `trusted_proxies = []`, `X-Forwarded-For: 203.0.113.7`: client IP is
  `127.0.0.1`.
- TCP peer in `trusted_proxies`, `X-Forwarded-For: 198.51.100.1, 203.0.113.7` (the client
  sent the first entry, the proxy appended the second): client IP is `203.0.113.7`.
- TCP peer in `trusted_proxies`, `X-Forwarded-For: 203.0.113.7, <a trusted proxy IP>`: client
  IP is `203.0.113.7`.
- `X-Real-IP`, `X-Client-IP` or `Forwarded` with an other address, from a trusted peer and
  from an untrusted peer: the header has no effect on the client IP.
- TCP peer in `trusted_proxies`, entry that is not a valid IP address: client IP is the TCP
  peer address.

The trusted proxy CIDRs come from the top-level config key `trusted_proxies` (owner decision
2026-12-09, D9):

- The value is a list of CIDR strings, for example `["10.0.0.0/8"]`. IPv4 and IPv6 CIDRs are
  allowed.
- The default is `[]`: the app trusts no proxy and always uses the TCP peer address.
- A bad value (not a list, an item that is not a string, a string that is not a valid CIDR)
  stops startup (fail closed).
- As built (ml-afc.11): startup also stops for the prefix 0 (`/0`), an IPv4-mapped CIDR, host
  bits that are not 0, an entry with no prefix, a zone ID (`%`) and short or octal IPv4 forms.
  Prefixes `/1` to `/7` are accepted.

## Errors

- Users see generic error pages with a request ID. `debug_errors: false` in prod.
- Details go to the log with the same request ID.
- The request ID of a client (as built, ml-y05.35.1.5, PR #157). `MqttLensWeb.RequestId` runs
  in the endpoint before `Plug.RequestId` does its work. It keeps the request header
  `x-request-id` only when there is exactly one such header with 20 to 200 characters from
  `A-Z`, `a-z`, `0-9`, `-` and `_`. So a reverse proxy can connect its log with the log of the
  app. In all other cases the app removes each `x-request-id` header and makes a new ID.

# Concerns and open questions

1. **Scope of the `/auth/*` limit (closed, as built, ml-afc.11).** The limit also applies to
   the static page `GET /auth/logged-out`. This was a choice with no owner decision. The owner
   can change it.
2. **Reconnect after the event limit stop (D3).** After the LiveView stops, the client
   reconnects and gets a new socket with a new event window. A client that sends events in a
   loop can repeat the cycle: 10 s of excess, stop, reconnect. Each cycle has one `rate_limited`
   log line and one mount. The socket limits (4 per session, 8 per user, 200 in total) still
   apply. Open:
   is a block for some time after the stop necessary? Proposal: no for the MVP.
# Citations

1. [Threat model](/architecture/threat-model.md)
2. [No Trusted Types](/decisions/0003-no-trusted-types.md)
3. [OIDC login](/features/oidc-login.md)
4. [Routes and LiveViews](/features/routes.md)
5. [Observability](/architecture/observability.md)
6. [BEAM resource safety](/architecture/resource-safety.md)
