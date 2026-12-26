---
type: decision
title: WebSocket, not SSE
description: Live updates use the LiveView WebSocket.
status: draft
tags: [websocket, liveview]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-26T01:13:45Z
x-mqttlens-source: docs/DESIGN.md §3, §4.4, §6
x-mqttlens-beads: [ml-muf, ml-y05.35.2.5, ml-40j.20]
---

# Context

The UI shows live updates of new messages for the selected subtree. LiveView runs the live updates on a WebSocket at `/live`.

# Decision

Use the LiveView WebSocket (WSS through the reverse proxy) for live updates. The sources do not give a comparison with SSE.

# Consequences

- A cross-site WebSocket hijack is a threat (T9). The controls are `check_origin`, the CSRF token in the connect parameters and a SameSite cookie.
- The CSP allows `connect-src 'self' wss://<host>`.
- The `/live` socket uses WebSocket only. Long-poll is off (owner decision 2026-12-11, ml-66o). A client that cannot use WebSocket gets no live updates.
- Limits: WebSocket frame size 64 KiB (`max_frame_size`), 4 sockets per session, 8 sockets per user, 200 sockets in total, 20 events per second per socket.
- The server closes the user's sockets at logout or session deletion.
- The reverse proxy must forward the WebSocket upgrade and must not close an idle `/live` connection too early. See "Reverse proxy contract" in [deployment](/architecture/deployment.md).

# Citations

1. [Web security](/features/web-security.md)
2. [Sessions](/features/sessions.md)
3. [Routes](/features/routes.md)
