---
type: decision
title: No IP allow-list
description: The app is public from the first deployment with no IP allow-list.
status: draft
tags: [security, exposure]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-23T18:45:00Z
x-mqttlens-source: docs/DESIGN.md header, §8.2, §14 (D2)
x-mqttlens-beads: [ml-muf, ml-40j.7]
---

# Context

mqtt-lens is exposed to the public internet. Security is the first design goal.

# Decision

D2: No IP allow-list. The app is public from the first deployment. The security review is a hard gate: no public route exists before it passes.

## Owner exception (2026-12-23)

The owner permits a public route before the M8 security review, for the first deployment only.

**Risk:** the public app has no security review yet. It has no IP allow-list, and it can read all
topics of the broker. The M8 security review still comes. For each other deployment, the gate
stays ([deployment](/architecture/deployment.md), "Owner decisions of 2026-12-23").

# Consequences

- A rate limit in the reverse proxy in front of `/auth/*` is still recommended. The app limit is the control; the proxy limit is an extra layer ("Reverse proxy contract" in [deployment](/architecture/deployment.md)).
- The security review ([MVP plan](/architecture/mvp-plan.md), step 7) is a hard gate before the first public route exists, with the one exception above.

# Citations

1. [Deployment](/architecture/deployment.md)
2. [MVP plan](/architecture/mvp-plan.md)
