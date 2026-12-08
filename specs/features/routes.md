---
type: feature
title: Routes and LiveViews
description: Route table, authentication per route, and the live_session rule.
status: draft
tags: [routes, liveview]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T09:10:00Z
x-mqttlens-source: docs/DESIGN.md §4.4
x-mqttlens-beads: [ml-6rc.2]
---

# Routes and LiveViews

| Route | Auth | Notes |
|---|---|---|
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
is a CI failure (a test lists the router's live routes).

# Local logout page

[OIDC login](/features/oidc-login.md) step 3 has local logout: `logout = "local"`, or
`logout = "auto"` and discovery has no `end_session_endpoint`.

- `DELETE /auth/logout` deletes the session and closes the sockets. Then it sends a 303
  redirect to `/auth/logged-out`.
- `GET /auth/logged-out` shows a static page. The page tells the user that the mqtt-lens
  session has ended and that the OIDC provider session can still be active. The page has a
  link to `/auth/login`. It does not redirect to `/auth/login`.
- The page is not a LiveView. It needs no session. It does not use session data.
- The page shows no user data. It does not use query parameters or cookies. The page is the
  same for each request.
- The page has the same response headers as all other HTML pages
  ([web security](/features/web-security.md)).

# Concerns and open questions

1. **Redirect after logout.** OIDC login step 3 says "show a page". This spec uses a 303
   redirect to a GET page (post/redirect/get), so a browser reload does not send the DELETE
   again. The owner must confirm this.
2. **`post_logout_redirect_uri`.** RP-initiated logout sends `post_logout_redirect_uri`. No
   spec gives its value. Open: is it `https://<host>/auth/logged-out`? If yes, the page text
   must also be correct after RP-initiated logout, because then the provider session has ended.
   This needs a change to OIDC login.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [OIDC login](/features/oidc-login.md)
3. [Web security](/features/web-security.md)
