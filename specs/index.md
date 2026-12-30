---
okf_version: "0.3"
title: mqtt-lens specifications
description: Design, features, decisions, process and reviews of mqtt-lens, a read-only MQTT topic viewer with OIDC login.
license: Apache-2.0
---

# mqtt-lens specifications

## Architecture and cross-cutting design

- [Code layout](/architecture/code-layout.md): Planned source tree of the application.
- [Kubernetes deployment](/architecture/deployment.md): Pod and release security, network policy, configuration and secrets.
- [MVP plan](/architecture/mvp-plan.md): Frozen MVP scope, the freeze rule, and the ordered build steps, with the security review as a hard gate.
- [Logging, audit and metrics](/architecture/observability.md): Log events, filtered parameters and Prometheus metrics.
- [Architecture overview](/architecture/overview.md): Goals, non-goals, request path and technology stack of mqtt-lens.
- [BEAM resource safety](/architecture/resource-safety.md): Store limits, process limits and atom safety.
- [Supervision tree and data flow](/architecture/supervision-tree.md): Application supervisor children, the LiveView process model, and the data flow for one message.
- [Supply chain](/architecture/supply-chain.md): Dependency pinning, CI gates and supply chain controls.
- [Tests](/architecture/testing.md): Test levels and what each level checks.
- [Threat model](/architecture/threat-model.md): Assets, attackers, threats T1-T20, planned publish threats T21-T28, controls and accepted residual risks.

## Features

- [Authorization](/features/authorization.md): Role model, server-side checks and the LiveView event rule.
- [Broker ingest](/features/broker-ingest.md): Broker-neutral MQTT connection, the subscribe-only broker user, and subscriptions.
- [OIDC login](/features/oidc-login.md): Provider requirements, OIDC config values and the Authorization Code + PKCE login flow for any OIDC provider.
- [Send payloads (publish)](/features/publish.md): PLANNED, a user cannot send yet; the role permission, the [publish] table with its startup checks, the session values, the send connection, the audit writer and the one send function with its limits are built, the page is not. Rules for sending a payload to an MQTT topic: opt-in, role permission, second connection, confirmation, limits, audit and loss of access.
- [Routes and LiveViews](/features/routes.md): Route table, authentication per route, and the live_session rule.
- [Sessions and socket lifetime](/features/sessions.md): Server-side sessions, cookie settings, timeouts and socket lifetime.
- [Web security](/features/web-security.md): Response headers, rendering of untrusted content, cross-site protection, request limits and errors.

## Decisions

- [Elixir and Phoenix LiveView](/decisions/0001-elixir-phoenix-liveview.md): The application uses Elixir and Phoenix LiveView. It replaced the v1 Rust and TypeScript design.
- [WebSocket, not SSE](/decisions/0002-websocket-not-sse.md): Live updates use the LiveView WebSocket.
- [No Trusted Types](/decisions/0003-no-trusted-types.md): The CSP does not use trusted-types none.
- [emqtt without QUIC](/decisions/0004-emqtt-without-quic.md): The MQTT client is emqtt built without QUIC, with a quicer override.
- [No IP allow-list](/decisions/0005-no-ip-allow-list.md): The app is public from the first deployment with no IP allow-list.
- [Public repository and personal accounts](/decisions/0006-public-repo.md): The repository is public on the personal GitHub account, with GHCR, Apache-2.0 and a noreply git identity.
- [beads, OKF and orchestrator process](/decisions/0007-beads-okf-orchestrator-process.md): Agents work through beads issues, OKF specs and an orchestrator that never writes code.
- [beads server mode and private remote](/decisions/0008-beads-server-mode-private-remote.md): beads runs in server mode with telemetry off, and syncs to a separate private repository.
- [Toolchain versions](/decisions/0009-toolchain-versions.md): The toolchain versions come from Spike S0.
- [OIDC provider is a deployment value](/decisions/0010-oidc-provider-deployment-value.md): The OIDC provider, its issuer, client, group claim and groups are deployment values. Keycloak is the reference provider.
- [Reference broker EMQX 6.2.2](/decisions/0011-reference-broker-emqx.md): EMQX 6.2.2 is the reference and test broker. It is not a requirement.
- [Merge on the owner's word](/decisions/0012-merge-on-owner-word.md): The main session or the orchestrator runs the rebase merge only on the owner's word for each PR or batch. Role agents never merge.
- [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md): The app needs only standard MQTT and standard OIDC. EMQX and Keycloak stay the reference and test setup. The role format is ready for publish after the beta.
- [Anonymous broker access as an explicit opt-in](/decisions/0014-anonymous-broker-opt-in.md): The key anonymous = true in [broker] lets the app connect with no username and no password. It is an exception to the subscribe-only broker user rule of decision 0013. The default stays fail closed.
- [Deployment method](/decisions/0015-deployment-method.md): The owner pushes a tag, a workflow publishes the signed image and the OCI Helm chart, and the owner installs the chart with helm by hand. The cluster pulls the image by digest.
- [Sending payloads as an explicit opt-in](/decisions/0016-publish-opt-in.md): PLANNED, not in the code. Users with a publish role can send payloads, also with an anonymous broker (option A). The default is no sending. A second broker user with a narrow ACL (option B) stays the recommended control.

## Development process

- [Continue on any machine](/process/any-machine.md): Setup of a new machine, session start and end, and the rules that let a Claude session on any machine continue the work at any time.
- [beads issue database](/process/beads.md): Setup results of Spike S0, issue structure, labels, task content and command reference.
- [Environments, release and maintain](/process/environments-release-maintain.md): Agent autonomy per environment, rollback and maintain loop.
- [Agent evals](/process/evals.md): Plan for continuous agent evals after the MVP.
- [Guardrails](/process/guardrails.md): Hooks, git hooks and CI, REVIEW.md, CLAUDE.md verification block and GitHub settings.
- [OKF specs](/process/okf-specs.md): OKF format and layout of the specs/ source of truth.
- [The orchestrator](/process/orchestrator.md): Enforcement, session start, dispatch rules and reports.
- [Development process overview](/process/overview.md): Sources of the process, principles and the development loop.
- [Repository layout](/process/repo-layout.md): Target layout of the repository.
- [Roles](/process/roles.md): Roles, what each role does and never does, and how the limits are enforced.

## Reviews

- [Spike S0](/reviews/spike-s0.md): Status and results of Spike S0.

