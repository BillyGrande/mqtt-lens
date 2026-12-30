---
type: feature
title: Sessions and socket lifetime
description: Server-side sessions, cookie settings, timeouts and socket lifetime.
status: draft
tags: [auth, sessions, security]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §4.3, §4.5
x-mqttlens-beads: [ml-6rc.2, ml-afc.2, ml-afc.12.1, ml-afc.5, ml-afc.5.1, ml-40j.9, ml-40j.10, ml-orl.6, ml-orl.5, ml-orl.17]
---

# Sessions

- The Phoenix cookie session is **signed and encrypted** (`encryption_salt` set), and it holds
  **only a session token**. All session data is on the server.
- Session token: 256 bit from `:crypto.strong_rand_bytes/1`. The ETS key is SHA-256(token),
  so a heap dump does not give a usable token. The client functions hash the token before the
  `GenServer.call`, so the raw token is not in a call message, in `format_status/1` output or
  in a crash report ([supervision tree](/architecture/supervision-tree.md), "Crash reports
  (T17)"). An unknown call to `Auth.Sessions` gets `{:error, :unexpected_call}` and the process
  keeps running, so no sessions are lost. An unknown cast or info is dropped.
- Cookie `__Host-mlens`: `Secure; HttpOnly; SameSite=Lax; Path=/`, no `Domain`.
  - `Lax`, not `Strict`: the first request after the OIDC provider redirect is cross-site.
    CSRF protection comes from [web security](/features/web-security.md).
  - The test exception for an `http://localhost` redirect URI ([OIDC login](/features/oidc-login.md))
    does not change these attributes. Browsers treat `http://localhost` as a secure context.
- Idle timeout 30 min. Absolute timeout 8 h. Then the user must log in again.
- Max 5 sessions per `sub`. The oldest session is deleted.
- Max 10 000 sessions in total. When full, new logins get 503 (no eviction of active users).
- A sweeper process deletes expired sessions and flows every minute.
- `secret_key_base` and the salts come from secret files ([deployment](/architecture/deployment.md)), not from source code.

## Session values for sending (as built)

ml-orl.6, PR #197. Sending is planned ([publish](/features/publish.md)); no page calls
`MqttLens.Publish`, the one send function (ml-orl.7), yet. Each session has three more values,
set at create. No event and no activity changes them.

| Value | Content |
|---|---|
| `publish_scope` | The permission to send (`PublishScope`). It permits nothing with sending off or with no valid value. |
| `session_ref` | 16 lower-case hexadecimal digits, random. It names the session in logs and gives no access. |
| `send_window_ends_at` | The end of the send window on the clock of `Auth.Sessions`. `nil` is a closed window. |

- `Sessions.create/1` takes the optional keys `publish_scope` and `send_window_ms` (the length
  from now). A missing or bad value gives a permission that permits nothing, or a closed window.
  `create_with_ref/1` also returns the `session_ref`.
- `Sessions.send_access(token)` returns `sub`, `roles`, `session_ref`, `publish_scope` and
  `send_window` (`{:open, left_ms}` or `:closed`). A session that is not valid gives an error,
  as `lookup/1`. The call does not change the last activity.
- `MqttLensWeb.Auth` `on_mount` assigns `session_ref` and `send_access`, a 0-arity function
  that holds the token and calls `send_access/1`. `MqttLens.Publish` takes it from the
  page (ml-orl.7), but no page calls `MqttLens.Publish` yet.
- The window can end up to 5 s later than `auth_time` plus the window
  ([publish](/features/publish.md), "Send window (as built)").

# Socket lifetime (T12)

- The upgrade of `/live/websocket` needs a valid session (as built, ml-40j.9, PR #137).
  `MqttLensWeb.LiveSocket` looks up the session token of the session cookie. It answers 403
  and starts no WebSocket process when:
  - the request has no session cookie, or a bad one,
  - the CSRF token in the connect parameters is missing or wrong, or
  - the server has no live session for the token (logout, expiry, app restart).

  The check does not change the last activity of the session, and it writes no log line of
  its own.
- What the browser does after a refused or failed socket (`assets/js/app.js`). The browser
  does not give the HTTP status of the upgrade to the page. Thus the page sends `HEAD /`
  after each socket error:
  - The answer is a redirect to `/login`: the page stops the socket and goes to `/login`.
  - No answer, or an error answer: the page does not change, and the socket tries again. Thus
    a short time with no app does not end the page.
  - A success answer (the session is valid): the socket tries again. After 10 failed tries
    the page loads again, because its CSRF token can be old (for example after
    a new login in another tab). It does not load again before a socket connects. A successful
    socket connect sets the count back to 0.
- At login, the session gets a `live_socket_id` = `"sessions:<token hash>"`.
- At logout or session deletion, the app broadcasts `"disconnect"` on that ID. Phoenix closes
  every LiveView socket of that session.
- Rule for a failed broadcast (owner decision 2026-12-11, ml-afc.5):
  - `Auth.Sessions` deletes the ETS row first, then broadcasts. Thus the session is gone in
    each case (fail closed).
  - If the broadcast raises or returns an error (for example, `Phoenix.PubSub` is not
    running), `Auth.Sessions` does not stop. Its other sessions stay.
  - It logs one fixed event. The event has no token, no token hash and no `live_socket_id`.
  - The LiveView check every 60 s (next item) then closes the sockets of that session.
  - The start order puts `Phoenix.PubSub` before `Auth.Sessions`
    ([supervision tree](/architecture/supervision-tree.md), "Start order").
- Each LiveView checks its session every 60 s (`:timer` message). If the session is gone or
  expired, it redirects to `/login`.
- The idle timeout counts user events, not server pushes. An open tab without user activity
  expires after 30 min.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Web security](/features/web-security.md)
3. [Supervision tree](/architecture/supervision-tree.md)
