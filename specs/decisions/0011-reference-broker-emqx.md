---
type: decision
title: Reference broker EMQX 6.2.2
description: EMQX 6.2.2 is the reference and test broker. It is not a requirement.
status: draft
tags: [mqtt, emqx]
generated:
  by: claude-opus-5-5
  at: 2026-12-08T09:00:00Z
x-mqttlens-source: docs/DESIGN.md §14 (D4)
x-mqttlens-beads: [ml-6rc.1]
---

# Context

The application needs a broker for development and tests.

# Decision

D4: Reference and test broker: EMQX 6.2.2. Integration tests run against it in Docker.

EMQX is not a requirement. The app works with any MQTT 3.1.1 or 5.0 broker that meets the broker requirements in [broker ingest](/features/broker-ingest.md) ([decision 0013](/decisions/0013-broker-and-provider-agnostic.md)).

# Consequences

Local and CI integration use Docker Compose with EMQX 6.2.2 and Keycloak (`make integration`).

# Citations

1. [Testing](/architecture/testing.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Environments](/process/environments-release-maintain.md)
4. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
