---
type: feature
title: Routes and LiveViews
description: Route table, authentication per route, and the live_session rule.
status: draft
tags: [routes, liveview]
generated:
  by: claude-opus-5-5
  at: 2026-12-09T16:01:10Z
x-mqttlens-source: docs/DESIGN.md §4.4
x-mqttlens-beads: [ml-6rc.2, ml-afc.12]
---

# Routes and LiveViews

| Route | Auth | Notes |
|---|---|---|
| `/login` (login page) | none | GET only. Static page. See "Login page". |
| `/auth/login`, `/auth/callback` | none | Rate-limited per IP. |
| `/auth/logout` | session | DELETE with CSRF token. |
| `/auth/logged-out` (local logout page) | none | GET only. Static page. See "Local logout page". |
| `/` (LiveView `TopicsLive`) | session | Tree, topic detail, live updates. |
| `/live` (LiveView socket) | session | `check_origin` on. Session from `connect_info`. |
| `/assets/*` | none | Static, digested files only. |
| `/healthz`, `/readyz`, `/metrics` | none | `OpsEndpoint` on port 9090 only. Not in the HTTPRoute. |

All other paths: 404. No JSON API. No LiveDashboard. No `/dev/*` routes in the release.

All LiveViews are in one `live_session :authenticated` with
`on_mount: [{MqttLensWeb.Auth, :require_session}]`. A LiveView outside this `live_session`
is a CI failure (a test lists the router's live routes). A request to a live route without a
valid session redirects to `/login`. This applies to `/` and to the LiveView socket connect.

# Login page

Owner decision 2026-12-09 (D5, ml-afc.12). The MVP has its own simple login page.

- `GET /login` shows a static mqtt-lens page with the app name and one "Log in" button.
- The button starts the OIDC flow at `GET /auth/login` ([OIDC login](/features/oidc-login.md),
  "Login flow"). The button is a submit button in a form with `method="get"` and
  `action="/auth/login"`. `GET /auth/login` stays a GET route, as the login flow says.
- `/` without a valid session redirects to `/login`.
- The page is not a LiveView. It needs no session. It does not use session data.
- The page shows no user data. It does not use query parameters or cookies. The page is the
  same for each request.
- The page has the same response headers as all other HTML pages
  ([web security](/features/web-security.md)). It has no inline script and no inline style.
  The form target is on the app origin, so CSP `form-action 'self'` allows it.

# Local logout page

[OIDC login](/features/oidc-login.md) step 3 has local logout: `logout = "local"`, or
`logout = "auto"` and discovery has no `end_session_endpoint`.

- `DELETE /auth/logout` deletes the session and closes the sockets. Then it sends a 303
  redirect to `/auth/logged-out` (owner decision 2026-12-09, D6).
- RP-initiated logout uses `post_logout_redirect_uri` = `<app base URL>/auth/logged-out`
  (owner decision 2026-12-09, D7). Thus the user also comes to this page after the provider
  logout.
- `GET /auth/logged-out` shows a static page. The page tells the user that the mqtt-lens
  session has ended and that the OIDC provider session can still be active. This text is true
  after local logout and after RP-initiated logout. The page has a link to `/auth/login`. It
  does not redirect to `/auth/login`.
- The page is not a LiveView. It needs no session. It does not use session data.
- The page shows no user data. It does not use query parameters or cookies. The page is the
  same for each request.
- The page has the same response headers as all other HTML pages
  ([web security](/features/web-security.md)).

# Concerns and open questions

1. **Redirect after logout (closed, owner decision 2026-12-09, D6).** Local logout sends a
   303 redirect to `GET /auth/logged-out` (post/redirect/get), so a browser reload does not
   send the DELETE again. OIDC login step 3 states this.
2. **`post_logout_redirect_uri` (closed, owner decision 2026-12-09, D7).** The value is
   `<app base URL>/auth/logged-out`. The page text is correct after both kinds of logout.
   OIDC login step 3 states this.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [OIDC login](/features/oidc-login.md)
3. [Web security](/features/web-security.md)
