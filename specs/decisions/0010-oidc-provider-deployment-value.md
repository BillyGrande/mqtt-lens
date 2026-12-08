---
type: decision
title: OIDC provider is a deployment value
description: The OIDC provider, its issuer, client, group claim and groups are deployment values. Keycloak is the reference provider.
status: draft
tags: [oidc, keycloak]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T09:00:00Z
x-mqttlens-source: docs/DESIGN.md §14 (D1)
x-mqttlens-beads: [ml-6rc.1]
---

# Context

The repository is public and generic. See [public repository](/decisions/0006-public-repo.md).

# Decision

D1: The OIDC provider is a deployment value. The issuer, the client, the group claim and the groups are deployment values. They are not in this repository.

The first deployment uses a Keycloak realm that brokers Entra ID. This is an example, not a requirement. The app works with any provider that meets the provider requirements in [OIDC login](/features/oidc-login.md) ([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).

# Consequences

The reference and test setup in the repository is Keycloak. Keycloak can broker a corporate IdP (for example Entra ID).

# Citations

1. [OIDC login](/features/oidc-login.md)
2. [Public repository](/decisions/0006-public-repo.md)
3. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
