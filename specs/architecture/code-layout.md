---
type: architecture
title: Code layout
description: Planned source tree of the application.
status: draft
tags: [code-layout]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-23T18:45:00Z
x-mqttlens-source: docs/DESIGN.md §12
x-mqttlens-beads: [ml-mna.2, ml-afc.11, ml-dek.2, ml-dek.3, ml-dek.6, ml-40j.4, ml-40j.7]
---

# Code layout

```
lib/
  mqtt_lens/
    application.ex       supervision tree
    config.ex            load + validate config (fail closed)
    config/
      broker.ex          [broker] table, mqtt_password, startup warning (built, ml-mna.2)
      limits.ex          [limits] table, startup checks (built, ml-mna.2)
    auth/
      oidc.ex            oidcc provider, login, callback, logout
      flows.ex           login flow state (ETS, TTL)
      sessions.ex        session store (ETS), sweeper, live_socket_id
    authz.ex             topic matcher, Scope, visible?/2, narrow/2
    broker.ex            emqtt client, subscribe, reconnect
    store.ex             topic tree, history, byte budget (ETS)
    dispatcher.ex        batching → PubSub
    display.ex           sanitize, hex, JSON pretty, cut
    rate_limit.ex        Hammer
  mqtt_lens_web/
    endpoint.ex          main endpoint (:4000)
    ops_endpoint.ex      health + metrics (:9090)
    router.ex            pipelines, CSP, live_session
    auth.ex              on_mount hooks, plugs
    controllers/auth_controller.ex
    client_ip.ex         client IP behind a trusted proxy
    live_limits.ex       LiveView socket and event limits
    live/topics_live.ex  the MVP UI
    live/topic_tree.ex   visible child levels of a tree node
    live/live_events.ex  allow-list of LiveView events
    components/          tree, message list, payload view
assets/                  CSS (Tailwind), app.js (LiveView client, no data hooks)
config/                  config.exs, dev.exs, test.exs, runtime.exs
deploy/                  Helm chart (helm/mqtt-lens), docker-compose.yml, EMQX ACL example, Keycloak realm example
docs/                    this design
```
