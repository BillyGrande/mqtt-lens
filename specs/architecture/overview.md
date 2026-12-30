---
type: architecture
title: Architecture overview
description: Goals, non-goals, request path and technology stack of mqtt-lens.
status: draft
tags: [architecture, overview]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §1, §3
x-mqttlens-beads: [ml-6rc.1, ml-gc6, ml-afc.12, ml-hp6, ml-muf, ml-afc.4, ml-afc.11, ml-627.2, ml-40j.10, ml-y05.35.3.1, ml-y05.35.3.2, ml-40j.16, ml-bf6, ml-40j.19, ml-orl, ml-orl.1, ml-orl.3, ml-orl.16, ml-orl.6, ml-orl.5, ml-orl.17, ml-orl.7, ml-orl.18]
---

# Overview

Status: DRAFT v3 for review (2026-11-24). Elixir + Phoenix LiveView. No implementation yet.
(v1 was a Rust + TypeScript design. It was replaced on 2026-11-24.)
How we build it: [development process](/process/overview.md).

mqtt-lens is a web UI to look at MQTT topics and messages, like AKHQ for Kafka.
It runs in Kubernetes (the v0.1 beta runs with Docker Compose). Users log in with OIDC.
**mqtt-lens is broker-agnostic and OIDC-provider-agnostic.** It needs only standard MQTT 3.1.1
or 5.0 ([broker ingest](/features/broker-ingest.md)) and a standard OIDC provider
([OIDC login](/features/oidc-login.md), "Provider requirements").
The reference and test setup is EMQX and Keycloak. Keycloak can broker a corporate IdP
(for example Entra ID) ([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).
**It is exposed to the public internet with no IP allow-list. Security is the first design goal.**

**This is a personal, generic open project.** The repository contains no employer names,
hostnames, IP addresses, realm names or other deployment details. A deployment keeps its
own values (OIDC issuer, client, groups, broker host) in its own deployment repository.

# Goals and non-goals

## MVP goals

The MVP scope is frozen (owner decision 2026-12-09, [MVP plan](/architecture/mvp-plan.md), "Frozen MVP scope").

1. OIDC login (Authorization Code + PKCE) against any OIDC provider that meets the provider requirements.
2. Role-based visibility: a user sees only the topics that their groups allow.
3. Topic tree with message counts and the last message.
4. Live updates of new messages for the selected subtree.
5. Payload view as text, pretty JSON, or hex.
6. One broker for each deployment. Any MQTT 3.1.1 or 5.0 broker that meets the broker requirements.
7. **Read-only.** The MVP and the v0.1 beta have no publish feature. The release cannot send.
   The role format is ready for publish later ([authorization](/features/authorization.md)).
   After the MVP, sending payloads is planned as an opt-in with default off (owner decision
   2026-12-28, [decision 0016](/decisions/0016-publish-opt-in.md)). A release cannot send.
8. Container image (amd64 + arm64), Helm chart (`deploy/helm/mqtt-lens`), health and metrics endpoints.

## Not in the MVP (later stages)

- Publish (stage 2, M12, planned): an opt-in setting, a `publish` role key, a second MQTT
  connection (with a second broker user, or anonymous with its own opt-in) and an audit log
  ([publish](/features/publish.md), [decision 0016](/decisions/0016-publish-opt-in.md)).
  The app cannot send yet. The `[publish]` table with its startup checks, the role key, the
  audit writer, the session values, the send connection and the one send function with its limits
  (`MqttLens.Publish`) are built. No page calls it yet, and a release does not start with
  `publish.enabled = true`.
- Short history per topic (view). The `Store` keeps `history_per_topic` as specified, but the UI does not show it in the MVP.
- Docker Compose beta (M7-lite, ml-6rc.3).
- More than one broker (stage 3).
- Search in history, export, payload decoders.
- High availability (more than one replica, Erlang clustering).
- OIDC back-channel logout.

## Non-goals

- Broker administration (clients, listeners, rules). Use the admin tool of the broker for this
  (for example the EMQX dashboard).
- Long-term message storage. Use Kafka or a database for this.
- Broker-specific or provider-specific features: no broker HTTP API, no `$SYS` parsing, no
  provider admin API, no Microsoft Graph call.
- User-defined broker connections. **The operator configures brokers. Users cannot
  enter a host.** (MQTT Explorer lets users enter a host. On a public service, that
  gives an attacker an SSRF path into the cluster network.)

# Architecture

```
Internet
   │ HTTPS + WSS (TLS at Traefik, cert-manager certificate)
   ▼
Traefik Gateway ── HTTPRoute ── rate-limit middleware only (no IP allow-list)
   │ HTTP :4000 (cluster network only)
   ▼
mqtt-lens pod (one replica, one BEAM node, distribution OFF)
   │
   ├─ MqttLensWeb.Endpoint      :4000  router, LiveView socket, static assets
   ├─ MqttLensWeb.OpsEndpoint   :9090  /healthz, /readyz, /metrics (not routed)
   │
   └─ Application supervisor (see supervision tree)
```

The diagram shows the reference deployment with Traefik. The app has no rule for one specific proxy. Each reverse proxy that obeys the "Reverse proxy contract" in [deployment](/architecture/deployment.md) is correct.

The process tree below the pod is in [supervision tree](/architecture/supervision-tree.md).

# Stack

| Part | Choice | Reason |
|---|---|---|
| Language | Elixir 1.20.5 on Erlang/OTP 28.5.0.8 (pinned in `.tool-versions`; S0-tested) | Type inference for all constructs; memory-safe VM. |
| Web | Phoenix 1.8.18 + LiveView 1.2.15 on Bandit 1.15 (S0-tested; pinned in `mix.lock`) | Server-rendered live UI, no public JSON API, HEEx auto-escaping. `compile --warnings-as-errors` is clean on 1.20.5. |
| Generator | `mix phx.new mqtt_lens --no-ecto --no-mailer --no-gettext --no-dashboard`, then remove daisyUI | No database, no mailer, no LiveDashboard. daisyUI is a git dependency from GitHub that we do not need. |
| OIDC | `oidcc` 3.9 (Erlang Ecosystem Foundation) | OpenID-certified. PKCE, nonce, claim and signature checks. No `oidcc_plug` (owner decision 2026-12-09, D4): the flow state stays in `Auth.Flows` (ETS). As built (ml-afc.4, PR #101): `oidcc` 3.9.2 only, see [OIDC login](/features/oidc-login.md), "As built (ml-afc.4, PR #101: D3 and D4)". |
| MQTT | `emqtt` 1.16.2 (EMQ) with `BUILD_WITHOUT_QUIC=1` **and** `{:quicer, ">= 0.0.0", only: :never_env, override: true}` | S0: the env var alone is not enough — Mix still compiles `quicer` (msquic, C). With the override, `_build` contains no `.so` file. CI fails if any `.so` appears in `_build`. Other deps: `gun`, `cowlib`, `getopt`. The build applies a local patch to its source ([supply chain](/architecture/supply-chain.md), "Patch of emqtt"). |
| JSON | Built-in `JSON` module for decoding (string keys); `Jason` (already a Phoenix dependency) for pretty print | No atoms from payloads. |
| Rate limit | `hammer` 7.6.1 with the ETS backend | The `/auth/*` limit per client (IPv4 address or IPv6 /64). The LiveView limits are in the app (`MqttLensWeb.LiveLimits`). |
| Client IP | Own module `MqttLensWeb.ClientIp`, no dependency (as built, ml-afc.11) | Correct client IP behind the reverse proxy. The proxy is in `trusted_proxies`. `remote_ip` cannot follow the rule of [web security](/features/web-security.md), "Request limits". |
| Logs | `logger_json` | Structured JSON logs. |
| Metrics | Own exporter `MqttLensWeb.Telemetry.Exporter` (telemetry handlers + ETS + text format), no new dependency (as built, ml-y05.35.3.2). | Prometheus text format on the ops endpoint. `telemetry_metrics_prometheus_core` had its last release in 2024-03 and is not used. |
| CSS / JS build | Tailwind 4.3.3 (GitHub release) and esbuild 0.25.4 (npm registry) standalone binaries, through the `tailwind` / `esbuild` Hex packages | No npm dependency tree. CI checks the SHA-256 of both binaries against values committed in the repo. `heroicons` is a git dependency: pin it by commit SHA, not by tag. |

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [Supervision tree](/architecture/supervision-tree.md)
3. [Development process](/process/overview.md)
4. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
