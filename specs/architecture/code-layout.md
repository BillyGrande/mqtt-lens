---
type: architecture
title: Code layout
description: Planned source tree of the application.
status: draft
tags: [code-layout]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §12
x-mqttlens-beads: [ml-mna.2, ml-afc.11, ml-dek.2, ml-dek.3, ml-dek.6, ml-40j.4, ml-40j.7, ml-y05.35.2.2, ml-627.3, ml-40j.11, ml-y05.35.3.1, ml-y05.35.3.2, ml-40j.15, ml-40j.16, ml-y05.35.1.5, ml-40j.17, ml-mna.10, ml-afc.5.7, ml-226, ml-40j.19, ml-orl.2, ml-orl.4, ml-orl.15, ml-orl.3, ml-orl.16, ml-orl.6, ml-orl.5, ml-orl.17, ml-orl.7, ml-orl.18]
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
      files.ex           file reads: regular file, at most 1 MiB
      publish.ex         [publish] table, mqtt_publish_password, stop of sending (built, ml-orl.3)
      startup.ex         runs the five loaders, one error for all (built, ml-mna.10)
    auth/
      oidc.ex            oidcc provider, login, callback, logout
      flows.ex           login flow state (ETS, TTL)
      sessions.ex        session store (ETS), sweeper, live_socket_id
      safe_call.ex       fixed exit reason for a failed call to flows and sessions
    authz.ex             topic matcher, Scope, visible?/2, narrow/2
    authz/publish_scope.ex  permission to send, apart from Scope; in the session, checked by publish.ex (built, ml-orl.2)
    audit.ex             writer of the audit lines of sending; started only with sending on (built, ml-orl.4)
    publish.ex           the one send function with all checks; no page calls it (built, ml-orl.7)
    publish/draft.ex     prepared message that the user did not confirm (built, ml-orl.7)
    publish/limits.ex    limits of sending, one process (built, ml-orl.7)
    broker.ex            emqtt client, subscribe, reconnect, readable connection state
    broker/connection.ex TLS options and fixed reason atoms of the two connections (built, ml-orl.5)
    publisher.ex         send connection; started only with sending on; publish.ex calls it (built, ml-orl.5)
    publisher/client.ex  behaviour of the send client and its emqtt adapter (built, ml-orl.5)
    store.ex             topic tree, history, byte budget (ETS)
    dispatcher.ex        batching → PubSub
    display.ex           sanitize, hex, JSON pretty, cut
    crash_reason.ex      reason rule of format_status/1 (broker, store, dispatcher)
    log_filter.ex        primary logger filter for crash reports and emqtt events
    rate_limit.ex        Hammer
  mqtt_lens_web/
    endpoint.ex          main endpoint (:4000)
    ops_endpoint.ex      health + metrics (:9090)
    router.ex            pipelines, CSP, live_session
    auth.ex              on_mount hooks, plugs
    request_id.ex        request ID of a client only with safe characters
    controllers/auth_controller.ex
    telemetry.ex         telemetry supervisor, owns the metric tables
    telemetry/exporter.ex  text of GET /metrics
    telemetry/drop_log.ex  rate-limited store_limit log
    client_ip.ex         client IP behind a trusted proxy
    live_limits.ex       LiveView socket and event limits
    live/topics_live.ex  the MVP UI
    live/topic_tree.ex   visible child levels of a tree node
    live/topic_tree_cache.ex  shared topic trees, one build for each view and change
    live/live_events.ex  allow-list of LiveView events
    components/          tree, message list, payload view, layout of the pages before the login
assets/                  CSS (Tailwind), app.js (LiveView client, hold of the message list,
                         no data hooks)
config/                  config.exs, dev.exs, test.exs, runtime.exs
patches/                 changes to the source of dependencies (emqtt_frame.patch)
deploy/                  Helm chart (helm/mqtt-lens), docker-compose.yml, EMQX ACL example, Keycloak realm example,
                         files of the kind install test (kind/)
scripts/ci/              CI scripts, for example kind.sh (kind install test) and patch-deps.sh
docs/                    this design
```
