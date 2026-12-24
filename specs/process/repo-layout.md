---
type: process
title: Repository layout
description: Target layout of the repository.
status: draft
tags: [process, layout]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-24T02:45:00Z
x-mqttlens-source: docs/DEVELOPMENT.md §10
x-mqttlens-beads: [ml-40j.4, ml-40j.7, ml-627.3, ml-40j.11, ml-y05.35.3.1, ml-40j.16]
---

# Repository layout (target)

```
CLAUDE.md                 under one page: commands (/process/guardrails.md), rules, "things Claude gets wrong"
AGENTS.md                 beads instructions (reviewed output of bd init)
REVIEW.md                 review passes, severity, nit cap
SECURITY.md               how to report a vulnerability
LICENSE                   Apache-2.0
.claude/
  agents/                 architect, test-author, implementer, verifier, reviewer,
                          security-reviewer, spec-keeper, scout
  settings.json           hooks (/process/guardrails.md)
  hooks/*.sh
.beads/                   beads config (data in Dolt, synced through refs/dolt/data)
specs/                    OKF bundle (/process/okf-specs.md)
lib/ test/ assets/ config/ priv/
deploy/                   generic Helm chart (helm/mqtt-lens) + docker-compose for EMQX + Keycloak
                          + files of the kind install test (kind/)
patches/                  changes to the source of dependencies (/architecture/supply-chain.md)
scripts/ci/               CI scripts, for example kind.sh (kind install test) and patch-deps.sh
evals/                    after the MVP (/process/evals.md)
.github/workflows/        ci.yml, integration.yml, e2e.yml, image.yml, chart.yml, kind.yml, publish.yml, weekly-scan.yml
Makefile                  setup | check | lint | test | integration | e2e | chart | kind | tamper  (non-zero exit on failure)
```
