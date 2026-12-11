---
type: feature
title: Web security
description: Response headers, rendering of untrusted content, cross-site protection, request limits and errors.
status: draft
tags: [web-security, csp, xss]
generated:
  by: claude-opus-5-5
  at: 2026-12-12T12:00:00Z
x-mqttlens-source: docs/DESIGN.md §6
x-mqttlens-beads: [ml-6rc.1, ml-afc.2.1, ml-afc.12, ml-afc.1, ml-66o, ml-66o.1, ml-afc.12.2]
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
  (A browser test checks that the console has no CSP violations.)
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
  yet (ml-afc.4). `check_origin` is not changed: it stays `https://` only (ml-afc.3).
- `put_secure_browser_headers/2` with these values in the router pipeline.
  `OpsEndpoint` sends no HTML.

## Rendering untrusted content (T5, T20)

Topic names and payloads come from A3. They are hostile input.

- All output goes through HEEx, which escapes by default.
- **`raw/1`, `Phoenix.HTML.raw`, `{:safe, _}` and `phx-no-format` with external data are banned.**
  A custom Credo check and a CI grep fail the build if they appear.
- No `phx-hook` reads payload data into `innerHTML`. Hooks get data only through
  `textContent` (a review rule; the MVP plans no hooks that display data).
- JSON view: decode with the built-in `JSON` module (string keys), then pretty-print with
  `Jason.encode!(value, pretty: true)`, then render as escaped text in `<pre>`.
- No auto-links, no Markdown, no images from payloads.
- Binary payloads (not valid UTF-8) show as hex only.
- Control characters (C0, C1) and bidi or invisible characters (U+200B–U+200F,
  U+202A–U+202E, U+2066–U+2069, U+FEFF) are shown as visible escapes like `⟨U+202E⟩`
  by `MqttLens.Display.sanitize/1`, before HEEx escaping.
- Display limit 64 KiB per payload. Bigger payloads are cut, with the original size shown.

Trusted Types: LiveView's client applies server HTML with DOM patching, so
`trusted-types 'none'` would break the app. Server-side escaping is the main control. The CSP
blocks inline and third-party scripts, so an injection that gets through cannot run a script
that is not on our origin.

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
| `/auth/*` per client IP | 10 per minute, burst 5 |
| LiveView events per socket | 20 per second (excess events ignored, then disconnect after 10 s of excess) |
| LiveView sockets per session | 4 |
| LiveView sockets in total | 200 |
| WebSocket frame size | 64 KiB (`max_frame_size` in the `websocket` options of the `/live` socket). The limit is 65 536 bytes for the full frame on the wire (header, mask key and payload), as Bandit counts it. A larger frame closes the socket with code 1009. |
| `/live` transport | WebSocket only. Long-poll is off: the `/live` socket has no `longpoll` option, and the client has no long-poll fallback. A request to `/live/longpoll` gets no long-poll session. |
| Request body | 16 KiB (`Plug.Parsers` `length`) |
| Event parameter length | 1 024 bytes |

The `/auth/*` rate limit is part of M4 (owner decision 2026-12-09, D9, task ml-afc.11).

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

## Errors

- Users see generic error pages with a request ID. `debug_errors: false` in prod.
- Details go to the log with the same request ID.

# Concerns and open questions

1. **Scope of the `/auth/*` limit.** The table says `/auth/*`. The rate limit task ml-afc.11
   names `GET /auth/login`, `GET /auth/callback` and `DELETE /auth/logout`. Open: does the limit
   also apply to the static page `GET /auth/logged-out`? A limit on this page gives no security
   value, but it is a simple prefix rule.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [No Trusted Types](/decisions/0003-no-trusted-types.md)
3. [OIDC login](/features/oidc-login.md)
