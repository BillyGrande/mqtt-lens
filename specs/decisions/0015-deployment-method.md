---
type: decision
title: Deployment method
description: The owner pushes a tag, a workflow publishes the signed image and the OCI Helm chart, and the owner installs the chart with helm by hand. The cluster pulls the image by digest.
status: draft
tags: [deployment, release, helm, supply-chain, security]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-24T02:45:00Z
x-mqttlens-beads: [ml-40j.3, ml-40j.2, ml-627.2, ml-627.3, ml-40j.7, ml-40j.12, ml-40j.16]
---

# Context

On 2026-12-23 the owner asked for a method to deploy the image to a Kubernetes cluster: first
the workflow for the image, then the Helm chart as an OCI artifact, then the other parts.

Before this decision, the specs had these gaps:

- No text said how an image gets from a tag to a cluster.
- [Code layout](/architecture/code-layout.md) said "kustomize" for the manifests. The owner's
  request selects Helm.
- [Environments, release and maintain](/process/environments-release-maintain.md) put the
  deployment in "its own deployment repo". It did not say what the chart in this repo is for.

These rules stay: the owner makes each tag and each deployment (H5,
[merge on the owner's word](/decisions/0012-merge-on-owner-word.md)), and no public route exists
before the M8 security review passes ([no IP allow-list](/decisions/0005-no-ip-allow-list.md)).

Later on 2026-12-23 the owner made two exceptions for the first deployment
([deployment](/architecture/deployment.md), "Owner decisions of 2026-12-23"):

- A public route is permitted before the M8 security review. The public app then has no security
  review yet. The review still comes.
- The owner told the main session to install the app on the cluster that the owner named. The
  owner still makes the tag.

# Decision

This is a proposal. It is not in force until the owner approves it.

1. **Tag.** The owner pushes a tag `vX.Y.Z` or `vX.Y.Z-<pre-release>` on a commit of `main`.
   No agent pushes a tag.
2. **Publish.** The tag starts one GitHub Actions workflow. It publishes the image to GHCR,
   then the Helm chart to GHCR as an OCI artifact. It signs the two digests with cosign keyless.
   The rules are in [supply chain](/architecture/supply-chain.md), "Publish workflow".
3. **Pin.** The published chart holds the digest of the published image. Thus one chart version
   selects one image. The owner selects the chart by version. The cluster pulls the image by digest.
4. **Install.** The owner (or the main session, on a direct instruction of the owner) verifies
   the signatures, then runs `helm upgrade --install` by hand.
   The steps are in [deployment](/architecture/deployment.md), "First deployment (owner steps)".
5. **Two repositories.** The chart in this repo is generic. The values of a real cluster are in
   the deployment repo of the owner. The split is below.
6. **No public route by default.** `httpRoute.enabled` and `ingress.enabled` are `false`.
   The M8 security review is the gate for a public route. The first deployment has an owner
   exception.

## Who owns which file

| Item | Place | Reason |
|---|---|---|
| Chart: templates, default values, schema, examples with `example.com` | This repo, `deploy/helm/mqtt-lens` | It is generic, and it changes together with the app. |
| Published chart and image | GHCR | The output of the workflow. |
| `values.yaml` of a real cluster, with the text of `mqtt-lens.toml`, and the selected chart version | The deployment repo of the owner (private) | It has host names and group names. [Decision 0006](/decisions/0006-public-repo.md) does not permit them in this repo. |
| Secret values | The secret source of the deployment. Never in git, in the chart or in the Helm values. | The chart only names the Secret (`existingSecret`). |

This solves the conflict between "the chart is in this repo" and "a deployment from its own
deployment repo". The deployment repo has no copy of the chart.

# Options for the install step

| | A. `helm upgrade` by hand | B. GitOps tool (Argo CD or Flux) | C. The workflow deploys |
|---|---|---|---|
| Who starts a deployment | The owner, with a command | A merge in the deployment repo | A tag |
| Agrees with "the owner deploys" (H5) | Yes, directly | Only if the owner alone can merge there | No. The tag and the deployment become one step. |
| New parts in the cluster | None | A controller with write access to the cluster, which needs its own upgrades | None |
| Cluster credentials | Stay on the machine of the owner | Stay in the cluster | A credential of the cluster in GitHub |
| Signature check | By hand, before each install | The tool can do it, if it is configured | In the workflow |
| Drift between git and the cluster | Not found automatically | Found, and corrected if configured | Not found automatically |
| Rollback | `helm rollback`, one command | A revert in git. A `helm rollback` by hand does not agree with the tool. | A new workflow run |
| Main risk | A command goes to the wrong cluster, or a step is forgotten | The controller is one more target with high privilege | A GitHub compromise gives access to the cluster |

## Recommendation

**Option A for the first deployment.** There is one app, one cluster and one operator. Option B
adds a privileged controller and does not remove an owner step. The kind test (ml-627.3) runs
the same Helm operations, so the method has a test before the first use.

Rules that decrease the risks of option A:

- Each `kubectl` and `helm` command names the kubeconfig file. No command uses the default context.
- The values file and the chart version are committed in the deployment repo before the install.
- The owner installs the chart file that was verified, not a second download.

Option C is refused: this is a public repo, and it must not have a credential of a cluster.

Examine option B again if one of these is true: the cluster already runs a GitOps tool, there is
a second environment, or a second person deploys. The change is small, because the chart and the
values file stay the same.

# Consequences

- A tag push is now a publish action, not only a mark in git. The "owner only" rule for tags is
  thus more important than before (open question 3).
- The image push of H5 is done by the workflow, on the tag of the owner. No person and no agent
  pushes an image or a chart by hand.
- A version is never published two times. A bad version is corrected with a new version.
- Agents test the chart only with `helm lint`, `helm template`, `helm package` and a kind cluster.
  Agents do not use a real cluster, except on a direct instruction of the owner.
- As built: the publish workflow (PR #132) and the chart (PR #133) are on `main`
  ([supply chain](/architecture/supply-chain.md), [deployment](/architecture/deployment.md)).
  The kind test (ml-627.3, PR #141) is on `main` too
  ([tests](/architecture/testing.md), "Kind install test").
- A cluster does not check signatures. The check is a step of the owner (option A).

# Open questions

1. **Approval of option A.** The owner confirms the recommendation, or selects option B.
2. **Private install before M8.** Closed for the first deployment by the owner exception of
   2026-12-23. Open for each other deployment: is an install with no HTTPRoute and no Ingress permitted before
   the M8 security review passes? The options and the proposal are in
   [deployment](/architecture/deployment.md), concern 4.
3. **Protection of the tag.** Agents on the machine of the owner use the GitHub account of the
   owner. GitHub cannot tell the two apart, so a tag rule for the account does not stop an agent.
   Is a second step necessary, for example a GitHub environment with a required reviewer on the
   publish jobs? It adds one click for each release. Proposal: yes, before the first tag. It is
   not in the contract of ml-40j.2, so it needs its own task.
4. **Publish before M8.** A published version is available to other people as soon as the GHCR
   packages are public. Proposal: before M8 passes, the owner pushes only pre-release tags (for
   example `v0.1.0-rc.1`), and the README says that the version has no security review. This is
   related to concern 1 of the beta in the [MVP plan](/architecture/mvp-plan.md).

# Citations

1. [Kubernetes deployment](/architecture/deployment.md)
2. [Supply chain](/architecture/supply-chain.md)
3. [Environments, release and maintain](/process/environments-release-maintain.md)
4. [Public repository and personal accounts](/decisions/0006-public-repo.md)
5. [No IP allow-list](/decisions/0005-no-ip-allow-list.md)
6. [Merge on the owner's word](/decisions/0012-merge-on-owner-word.md)
7. [MVP plan](/architecture/mvp-plan.md)
