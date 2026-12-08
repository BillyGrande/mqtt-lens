---
type: architecture
title: MVP plan
description: Ordered build steps for the MVP, with the security review as a hard gate.
status: draft
tags: [plan, mvp]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T09:00:00Z
x-mqttlens-source: docs/DESIGN.md §13
x-mqttlens-beads: [ml-6rc.1]
---

# MVP plan

1. Skeleton: `phx.new` with the flags in [architecture overview](/architecture/overview.md), `.tool-versions`, config validation, security
   headers, ops endpoint, release with distribution off, CI gates ([supply chain](/architecture/supply-chain.md)).
2. `Authz` matcher + `Scope` + property tests.
3. OIDC login, flows, sessions, socket lifetime + auth tests, against the reference provider
   (Keycloak) in Docker.
4. `Broker` + `Store` + `Dispatcher` + limits + resource tests, against the reference broker
   (EMQX) in Docker.
5. `TopicsLive`: tree, topic detail, live updates, payload views + LiveView and XSS tests.
6. Image (amd64 + arm64), manifests, NetworkPolicies.
7. Security review (Opus reviewer agent + human sign-off). **Hard gate: no public route before it passes.**
8. First deployment (public, OIDC login only).

Milestones: step 1 is M2, step 2 is M3, step 3 is M4, step 4 is M5, step 5 is M6, step 6 is M7,
step 7 is M8, step 8 is M9.

# v0.1 beta cut

Owner decision 2026-12-08 (epic ml-6rc). A v0.1 beta comes **before** the security review (M8)
and the first deployment (M9). A GitHub user runs the beta on their own machine.

| Milestone | In the beta |
|---|---|
| M3 core | Topic matcher, `Role`, `Scope`, and the role config load. Hardening nits of M3 are not a gate. |
| M4 | OIDC login, sessions, socket lifetime. OIDC stays in the beta. |
| M5 | Broker ingest, `Store`, `Dispatcher`, limits. |
| M6 | `TopicsLive`: tree, topic detail, live updates, payload views. |
| M7-lite | Container image and a Docker Compose file with EMQX and a demo Keycloak realm. No Kubernetes manifests, no NetworkPolicies. |

Rules for the beta:

- The beta is broker-agnostic and OIDC-provider-agnostic, and its role format is ready for
  publish ([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)). It has no publish code.
- Tests run only against EMQX and Keycloak. The README says "Tested with EMQX and Keycloak".
- The README has a BETA notice. The notice names the config key `insecure_http_issuer` and says
  that it is unsafe for production ([OIDC login](/features/oidc-login.md), "Test and development
  exception: http issuer").
- The beta Docker Compose file sets `insecure_http_issuer = true`, because its Keycloak has no
  TLS. Follow-up ml-627.1 (before M8 passes) adds a local CA and removes the exception.
- Review findings P2, P3 and nit go to M10. They do not block the beta.
- The owner makes the tag (H5).
- The beta is not a public deployment. Step 7 stays the hard gate before the first public route
  (M9).

## Concerns

1. **Beta without security review.** The beta does not pass M8. A user can still put the beta on
   the public internet. Proposal: the BETA notice says that the beta has no security review and
   must not be exposed to the internet. Owner decision is necessary.
2. **M7-lite and M7.** The full M7 (manifests, NetworkPolicies) comes after the beta and before M8.
