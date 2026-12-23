---
type: architecture
title: MVP plan
description: Frozen MVP scope, the freeze rule, and the ordered build steps, with the security review as a hard gate.
status: draft
tags: [plan, mvp]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-23T18:45:00Z
x-mqttlens-source: docs/DESIGN.md §13
x-mqttlens-beads: [ml-6rc.1, ml-gc6, ml-40j.7]
---

# Frozen MVP scope (owner decision 2026-12-09)

The MVP scope is frozen. The MVP is:

1. The app connects to one MQTT broker.
2. The frontend shows the subscribed topics in real time.
3. The app has a login page.

Feature milestones in the MVP:

| Milestone | In the MVP |
|---|---|
| M3 | `Authz`: topic matcher, `Role`, `Scope`. Per-role topic visibility stays in the MVP. |
| M4 | OIDC login, sessions, socket lifetime. The login stays OIDC as specified. Keycloak is the reference provider. |
| M5 | Broker ingest, `Store`, `Dispatcher`, limits. |
| M6 | `TopicsLive`: topic tree, topic detail, message count, last message, live updates, payload views (text, JSON, hex). **No topic history view.** |

Delivery steps M7 (image, Helm chart, NetworkPolicies), M8 (security review) and M9 (first
deployment) stay in the MVP with no change. M8 stays the hard gate before the first public route.

Owner exception 2026-12-23: for the first deployment, a public route is permitted before M8. The
public app then has no security review yet. The M8 review still comes
([deployment](/architecture/deployment.md), "Owner decisions of 2026-12-23").

Not in the MVP (after the MVP):

- The topic history view in `TopicsLive`. The `Store` keeps `history_per_topic` as specified
  ([resource safety](/architecture/resource-safety.md)). Only the UI does not show the history in the MVP.
- The Docker Compose beta (M7-lite, ml-6rc.3).

## Freeze rule

Until the MVP is done, a spec changes only for one of these reasons:

1. The code and the spec do not agree.
2. The owner makes an explicit decision.
3. A review finds a P0 or P1 security problem.

Review findings P2, P3 and nit, and items about spec wording, go to M10. They do not block the MVP.

# MVP plan

1. Skeleton: `phx.new` with the flags in [architecture overview](/architecture/overview.md), `.tool-versions`, config validation, security
   headers, ops endpoint, release with distribution off, CI gates ([supply chain](/architecture/supply-chain.md)).
2. `Authz` matcher + `Scope` + property tests.
3. OIDC login, flows, sessions, socket lifetime + auth tests, against the reference provider
   (Keycloak) in Docker.
4. `Broker` + `Store` + `Dispatcher` + limits + resource tests, against the reference broker
   (EMQX) in Docker.
5. `TopicsLive`: tree, topic detail, live updates, payload views + LiveView and XSS tests.
   No topic history view in the MVP (see "Frozen MVP scope").
6. Image (amd64 + arm64), Helm chart, NetworkPolicies.
7. Security review (Opus reviewer agent + human sign-off). **Hard gate: no public route before it passes.**
   One owner exception: the first deployment (2026-12-23).
8. First deployment (public, OIDC login only).

Milestones: step 1 is M2, step 2 is M3, step 3 is M4, step 4 is M5, step 5 is M6, step 6 is M7,
step 7 is M8, step 8 is M9.

# v0.1 beta cut

Owner decision 2026-12-08 (epic ml-6rc). A GitHub user runs the v0.1 beta on their own machine.

Changed by the owner decision 2026-12-09 ("Frozen MVP scope"): M7-lite (the Docker Compose beta,
ml-6rc.3) is not in the MVP. The beta release comes **after** the MVP. The old order "beta before
M8 and M9" is not valid now. The table and the rules below stay for the beta release after the MVP.

| Milestone | In the beta |
|---|---|
| M3 core | Topic matcher, `Role`, `Scope`, and the role config load. Hardening nits of M3 are not a gate. |
| M4 | OIDC login, sessions, socket lifetime. OIDC stays in the beta. |
| M5 | Broker ingest, `Store`, `Dispatcher`, limits. |
| M6 | `TopicsLive`: tree, topic detail, live updates, payload views. No topic history view. |
| M7-lite | After the MVP. Container image and a Docker Compose file with EMQX and a demo Keycloak realm. No Helm chart, no NetworkPolicies. |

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
  (M9), with the one owner exception of 2026-12-23.

## Concerns

1. **Beta without security review.** The beta does not pass M8. A user can still put the beta on
   the public internet. Proposal: the BETA notice says that the beta has no security review and
   must not be exposed to the internet. Owner decision is necessary.
2. **M7-lite and M7.** Changed 2026-12-09: the full M7 (Helm chart, NetworkPolicies) is in the MVP
   and comes before M8. M7-lite comes after the MVP.
3. **Order of the beta and M8.** Open question for the owner. With M7-lite after the MVP, the
   beta comes after M8. The beta then has a security review, but the review did not examine the
   Docker Compose setup or `insecure_http_issuer = true`. Concern 1 stays open until the owner
   decides it.
