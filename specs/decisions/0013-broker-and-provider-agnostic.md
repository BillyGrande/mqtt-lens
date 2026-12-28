---
type: decision
title: Broker and provider agnostic, publish-ready roles
description: The app needs only standard MQTT and standard OIDC. EMQX and Keycloak stay the reference and test setup. The role format is ready for publish after the beta.
status: draft
tags: [mqtt, oidc, authz, publish]
generated:
  by: claude-opus-5-6
  at: 2026-12-28T18:40:00Z
x-mqttlens-beads: [ml-6rc, ml-6rc.1, ml-mna.7, ml-orl, ml-orl.1]
---

# Context

Owner decision 2026-12-08 (epic ml-6rc): ship a v0.1 beta that a GitHub user runs on their own
machine. The users of the beta have different MQTT brokers and different OIDC providers. The
specs named EMQX and Keycloak as requirements in some places (the broker ACL, the CSP host, the
logout redirect, the group path format). The owner also wants publish after the beta, with no
break of the role config files.

# Decision

1. **OIDC-provider-agnostic.**
   - The app gets all OIDC endpoints from discovery. It has no hard-coded endpoint path.
   - The name of the group claim (`groups_claim`) and the format of the group values are
     config values. Examples: Keycloak group paths, Entra ID group object IDs (GUIDs),
     namespaced claim names.
   - The app reads the groups from the ID token or from userinfo (`groups_source`).
   - Logout is RP-initiated logout only when discovery has `end_session_endpoint`. Else logout
     is local.
   - Entra ID group overage is a documented limit. The app does not call Microsoft Graph. A
     user with overage gets no groups and a 403 page (fail closed).
   - Keycloak stays the reference and test provider.
   - Details: [OIDC login](/features/oidc-login.md), "Provider requirements" and "Config values".
2. **Broker-agnostic.**
   - The app needs only standard MQTT 3.1.1 or 5.0.
   - The broker user of the app is subscribe-only. This is a broker-neutral rule. An EMQX ACL
     is one example.
     Exception: the opt-in `anonymous = true`
     ([decision 0014](/decisions/0014-anonymous-broker-opt-in.md)).
   - The app does not depend on `$SYS` content or on a broker HTTP API.
   - EMQX stays the reference and test broker ([decision 0011](/decisions/0011-reference-broker-emqx.md)).
   - Details: [broker ingest](/features/broker-ingest.md).
3. **Publish-ready role format.**
   - The `[[roles]]` format can get `publish = [...]` later with no breaking change. `allow`
     and `deny` keep the read meaning. Every new key is optional and gives no new access by
     default. In the beta, a `publish` key stops startup.
   - Publish (after the beta) uses a second MQTT connection and a second broker user with a
     narrow publish ACL. The read connection stays subscribe-only.
   - Publish needs an audit log and its own threat-model pass before any publish code.
   - Overview goal 7 (no publish code in the release) stays for the beta.
   - Details: [authorization](/features/authorization.md), "Role format and publish".
   - **Changed by [decision 0016](/decisions/0016-publish-opt-in.md) (owner decision
     2026-12-28):** the second connection can also be anonymous, with its own opt-in (option A).
     The second broker user stays the recommended control. Publish is still not in the code.

# Consequences

- [OIDC login](/features/oidc-login.md) has a "Provider requirements" section, a config table,
  and a Keycloak "Reference setup" section.
- The CSP `form-action` names the issuer host, not a provider name
  ([web security](/features/web-security.md)).
- [Broker ingest](/features/broker-ingest.md) states the subscribe-only rule for every broker,
  with one exception ([decision 0014](/decisions/0014-anonymous-broker-opt-in.md)).
- The [MVP plan](/architecture/mvp-plan.md) has the v0.1 beta cut.
- The [threat model](/architecture/threat-model.md) gets two residual risks (local logout,
  broker with no per-user publish deny) and a section for the publish pass.
- CI tests only EMQX and Keycloak. Other brokers and providers depend on the written
  requirements. The beta README says "Tested with EMQX and Keycloak".
- Two connections for publish: a bug in the read path cannot publish, because the read user
  has no publish permission in the broker.

# Concerns and open questions

1. **Specs outside ml-6rc.1.** Some specs outside the Files list of ml-6rc.1 still name EMQX or
   Keycloak as a requirement: [deployment](/architecture/deployment.md) (egress "the EMQX
   listener port, Keycloak"), [sessions](/features/sessions.md) ("after the Keycloak
   redirect"), the `features/index.md` description of OIDC login, and the layout list in
   [OKF specs](/process/okf-specs.md) (no 0013). Follow-up task ml-6rc.2 changes them.
2. **Config for the second broker user.** Answered in [publish](/features/publish.md),
   section 2 (draft).
3. **Deny and publish.** Answered in [publish](/features/publish.md), P1.3 (draft): a `deny`
   filter also blocks publish, and there is no `deny_publish` key.

# Citations

1. [OIDC login](/features/oidc-login.md)
2. [Broker ingest](/features/broker-ingest.md)
3. [Authorization](/features/authorization.md)
4. [MVP plan](/architecture/mvp-plan.md)
5. [OIDC provider is a deployment value](/decisions/0010-oidc-provider-deployment-value.md)
6. [Reference broker EMQX 6.2.2](/decisions/0011-reference-broker-emqx.md)
7. [Anonymous broker access as an explicit opt-in](/decisions/0014-anonymous-broker-opt-in.md)
8. [Sending payloads as an explicit opt-in](/decisions/0016-publish-opt-in.md)
