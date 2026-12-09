---
type: architecture
title: Tests
description: Test levels and what each level checks.
status: draft
tags: [testing]
generated:
  by: claude-opus-5-5
  at: 2026-12-09T16:01:10Z
x-mqttlens-source: docs/DESIGN.md §11
x-mqttlens-beads: [ml-afc.12]
---

# Tests

| Level | What |
|---|---|
| Unit | Topic matcher, scope compilation, store limits, `Display.sanitize/1`, config validation. |
| Property | Matcher vs a simple reference implementation (`StreamData`). Random topics and filters, including `$`-topics. |
| LiveView | `Phoenix.LiveViewTest`: every event with a forbidden topic → no data in the render. Forged events. Unknown events. Long parameters. |
| Auth | Every live route redirects to login without a session. Socket connect without a session fails. Logout closes the socket. Idle and absolute expiry. Flow state used twice → rejected. Wrong `state` → 400. |
| Headers | CSP and all [web security](/features/web-security.md) headers on every response type. Cookie flags. |
| XSS corpus | Topic names and payloads with `<script>`, `<img onerror>`, `javascript:`, `"><svg onload>`, bidi overrides. Check that the rendered HTML contains only escaped text. Browser test (Playwright) that no script runs and the console has no CSP violation (stage 1b). |
| Resource | Flood the store with unique topics and big payloads; check the limits and the memory. Slow client → resync, not memory growth. Atom count is constant after a flood. |
| Integration | EMQX + Keycloak in Docker Compose (realm import). Full login, tree, live updates. |

## Full login test (owner decision 2026-12-09, D8)

The M4 "full login" test of the Integration row runs against the real Keycloak of
`make integration`. It has two sides:

- App side: in the test process, with `Phoenix.ConnTest` and `Phoenix.LiveViewTest`. No real
  HTTP listener of the app and no browser are necessary. `recycle/1` carries the app cookies.
  The app cookies keep `Secure` and the `__Host-` prefix.
- Keycloak side: `:httpc` (OTP, no new dependency) with a cookie map that the test keeps
  itself. The test sends each cookie that it got, also a `Secure` cookie over
  `http://localhost`.
- The back-channel calls of the app (discovery, token, JWKS, userinfo) go to the real
  Keycloak.
- The test never removes `Secure` or the `__Host-` prefix to make the test work
  ([OIDC login](/features/oidc-login.md), "Test exception: http://localhost redirect URI").
- A browser test (Playwright) stays for stage 1b.

## Coverage gate (as built, ml-1qx.2)

- `scripts/ci/coverage.sh` is part of `make check`. It runs `mix test --cover` and reads the summary. It can also read a saved report: `coverage.sh REPORT`.
- It passes only when `MqttLens.Authz`, `MqttLens.Authz.Scope`, `MqttLens.Authz.Role` and `MqttLens.Authz.Topic` each show exactly `100.00%`. It fails closed: a module that is missing from the report fails. It also fails when `mix test --cover` fails.
- `mix.exs` sets `test_coverage: [summary: [threshold: 0]]`. `mix test --cover` has no global threshold, so `coverage.sh` is the only coverage gate.
- `test/scripts/coverage_test.exs` proves both fail cases (module below 100% and module missing).
