---
type: feature
title: Sessions and socket lifetime
description: Server-side sessions, cookie settings, timeouts and socket lifetime.
status: draft
tags: [auth, sessions, security]
generated:
  by: claude-opus-5-5
  at: 2026-12-11T18:00:00Z
x-mqttlens-source: docs/DESIGN.md §4.3, §4.5
x-mqttlens-beads: [ml-6rc.2, ml-afc.2, ml-afc.12.1, ml-afc.5, ml-afc.5.1]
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

# Socket lifetime (T12)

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
