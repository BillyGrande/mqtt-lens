---
type: process
title: Environments, release and maintain
description: Agent autonomy per environment, rollback and maintain loop.
status: draft
tags: [process, release, maintain]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-24T08:38:59Z
x-mqttlens-source: docs/DEVELOPMENT.md §9
x-mqttlens-beads: [ml-40j.3, ml-40j.7, ml-40j.12, ml-40j.16, ml-40j.5, ml-40j.17]
---

# Environments, release and maintain

| Environment | Agent autonomy |
|---|---|
| Local (Docker Compose: EMQX 6.2.2 + Keycloak) | Free: agents start, stop and reset it. |
| kind cluster, local or in CI (`make kind`, ml-627.3) | Free, but only with its own kubeconfig file. Agents never read or change the default kubeconfig. |
| CI | Agents read results. Changes only through PRs. |
| Release (GHCR image and chart) | **Owner only (H5).** The owner makes and pushes the tag. The workflow publishes and signs. Agents prepare the changelog and a release PR. |
| Deployment (a real cluster) | **Owner.** The owner deploys the published chart with the values of the deployment repo. Agents run a command on a real cluster only on a direct instruction of the owner (see below). Role agents never. |

**Owner instruction 2026-12-23:** the owner told the main session to install the app on the
cluster that the owner named. The owner still makes the tag. A public route before the M8
security review is permitted for this deployment, so the public app has no security review yet
([deployment](/architecture/deployment.md), "Owner decisions of 2026-12-23").

## This repo and the deployment repo

The chart is in this repo, because it is generic and it changes together with the app. The
deployment is not in this repo. The deployment repo of the owner has the values of the real
cluster (host names, groups, broker) and the selected chart version. It has no copy of the chart.
The full split is in [decision 0015](/decisions/0015-deployment-method.md), "Who owns which file".

## Release steps

1. An agent prepares a release PR: the changelog and the version `X.Y.Z` in `mix.exs`.
2. The PR is merged on the owner's word ([decision 0012](/decisions/0012-merge-on-owner-word.md)).
3. The owner looks at the checks of the merged commit on `main`. All checks must pass.
4. **The owner makes the tag** `vX.Y.Z` (or `vX.Y.Z-<pre-release>`) on that commit and pushes
   it. An agent never does this. The publish stops if `X.Y.Z` is not the version in `mix.exs`.
5. The workflow publishes the signed image and the signed chart
   ([supply chain](/architecture/supply-chain.md), "Publish workflow"). The owner looks at the
   result.
6. **The owner deploys** ([deployment](/architecture/deployment.md), "First deployment (owner
   steps)"), or the main session on a direct instruction of the owner. A release does not start
   a deployment.

Each version is published only one time. Correct a bad version with a new version.

## Rollback and maintain

- **Rollback is the most rehearsed path:** immutable versioned images, the deployment pins a
  digest, rollback = point the deployment to the previous digest. Test it before the first public route.
  The owner does the rollback, or orders it. The steps are in [deployment](/architecture/deployment.md),
  "Rollback by digest".
- **Maintain (after the first deployment):** the app exports metrics ([observability](/architecture/observability.md)). Later, a
  `bands.yaml` with one metric first (for example login failures or 5xx rate), rolling baseline:
  1σ → log; 2σ → read-only diagnosis by an agent; 3σ → the agent may only open a PR or a pre-approved
  runbook. A breach becomes a new epic.
- Metrics of the process: first-pass CI success, time to first review, findings fixed without the
  owner, change failure rate, escaped defects.

# Citations

1. [Observability](/architecture/observability.md)
2. [Deployment method](/decisions/0015-deployment-method.md)
3. [Kubernetes deployment](/architecture/deployment.md)
4. [Supply chain](/architecture/supply-chain.md)
5. [Merge on the owner's word](/decisions/0012-merge-on-owner-word.md)
