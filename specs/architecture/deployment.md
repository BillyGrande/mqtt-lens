---
type: architecture
title: Kubernetes deployment
description: Pod and release security, network policy, configuration and secrets.
status: draft
tags: [deployment, kubernetes, security]
generated:
  by: claude-opus-5-5
  at: 2026-12-09T16:01:10Z
x-mqttlens-source: docs/DESIGN.md §8
x-mqttlens-beads: [ml-6rc.2, ml-6rc.1.12, ml-mna.7, ml-mna.7.2, ml-mna.7.8, ml-mna.7.9, ml-mna.8, ml-mna.2, ml-mna.10, ml-afc.12]
---

# Kubernetes

## Pod and release security

- `mix release`, built in a pinned `hexpm/elixir` builder image.
- Runtime image: a pinned minimal Debian slim (or Wolfi) image with only libc, `libcrypto`,
  CA certificates and `/bin/sh` (the release start scripts need it). No package manager in the final image where possible.
- **Erlang distribution off:** `RELEASE_DISTRIBUTION=none`. No EPMD, no distribution port,
  no cookie, no `remote` console. (T15)
- `runAsNonRoot: true`, UID/GID 65532.
- `readOnlyRootFilesystem: true` (a small `emptyDir` for `/tmp` if the release needs it),
  `allowPrivilegeEscalation: false`, capabilities drop `ALL`, `seccompProfile: RuntimeDefault`.
- `automountServiceAccountToken: false`. The app does not use the Kubernetes API.
- Requests and limits set. One replica.
- Pod Security Admission label `restricted` on the namespace.

## Network

- Ingress NetworkPolicy: port 4000 from the Traefik namespace only; port 9090 from the monitoring namespace only.
- Egress NetworkPolicy: DNS, the broker host and its MQTT listener port (from the config),
  and the OIDC provider. Nothing else (T14, T16).
  - The OIDC provider egress is the issuer origin: the scheme, the host and the port, as in
    [web security](/features/web-security.md). It is not a fixed provider name.
  - If discovery gives a back-channel endpoint (`token_endpoint`, `userinfo_endpoint`,
    `jwks_uri`) on another origin, the egress also allows that origin (host and port).
- HTTPRoute on the Traefik Gateway (HTTP and WebSocket). TLS certificate from cert-manager.
- No IP allow-list (decision [D2](/decisions/0005-no-ip-allow-list.md)): the app is public from the first deployment. A Traefik
  rate-limit middleware is still recommended in front of `/auth/*`.
- Because there is no allow-list, the security review ([MVP plan](/architecture/mvp-plan.md) step 7) is a hard gate before
  the first public route exists.

## Configuration and secrets

- Non-secret config: a ConfigMap with `mqtt-lens.toml` (roles, broker host, broker `client_id`,
  limits, public host, trusted proxy CIDRs). The `client_id` is not a secret.
- Trusted proxies (owner decision 2026-12-09, D9): the top-level key `trusted_proxies` is a
  list of CIDR strings of the proxies (Traefik) that the app trusts for `X-Forwarded-For`.
  The default is `[]` (trust no proxy). A bad value stops startup. Details: "Request limits"
  in [web security](/features/web-security.md).
- Secrets: a Kubernetes Secret (the deployment chooses the source, for example External Secrets), mounted as files:
  OIDC client secret, MQTT password, `secret_key_base`, signing and encryption salts.
  With `anonymous = true` in `[broker]` the Secret has no MQTT password file. If an entry
  with the name `mqtt_password` is there (a file, a directory or a symlink, also a broken
  symlink), startup stops ([broker ingest](/features/broker-ingest.md), "Anonymous broker
  access (opt-in)").
- `config/runtime.exs` reads the files. Startup fails (fail closed) on: a missing secret,
  an invalid filter, an `http://` issuer, a `check_origin` that is not an exact `https://`
  origin, a bad `trusted_proxies` value, or unknown config keys. For `mqtt_password` the rule is about the entry with that
  name in the secrets directory ([broker ingest](/features/broker-ingest.md), "The
  `mqtt_password` entry"):
  - `anonymous` absent or `false`: a missing entry, an empty or whitespace-only file, a
    directory, a broken symlink or a file that the app cannot read stops startup.
  - `anonymous = true`: an `mqtt_password` entry (a file, also an empty file, a directory or a
    symlink, also a broken symlink) or a `username` stops startup.
- As built (ml-mna.2): `config/runtime.exs` (prod only) reads the settings, then calls
  `MqttLens.Config.load!/2`, `MqttLens.Config.Broker.load!/2` and `MqttLens.Config.Limits.load!/1`.
  The results go to the app env keys `:roles`, `:oidc_origin`, `:broker` and `:limits`. The
  `[broker]` table is required, and there is no prod default or skip for it. The modules raise
  `MqttLens.Config.Error` one after the other, so a start with two faulty parts shows only
  the first error (ml-mna.2.5). The `:broker` value holds the password as a 0-arity function;
  the release reboot concern is open (ml-mna.2.1). A FIFO as secret file is not rejected
  (ml-mna.2.6). The fixture `test/support/image/mqtt-lens.toml` has a `[broker]` table with
  `anonymous` not set, and `test/support/image/secrets/mqtt_password` has an example value.
- The `http://` issuer rule has one exception: `insecure_http_issuer = true` **and** an
  `http://` issuer. This exception is for test and development only. Never use it in
  production. A production config never sets the key. With an `https://` issuer, the key does
  not change the `https://` rule. Details: "Test and development exception: http issuer" in
  [OIDC login](/features/oidc-login.md).

# Concerns and open questions

1. **Egress to a host name.** A Kubernetes NetworkPolicy allows IP blocks, not host names. The
   issuer host of a hosted OIDC provider can change its IP addresses. Open: does the deployment
   use a CNI with DNS-based egress rules, or an egress proxy? This is a deployment choice.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [No IP allow-list](/decisions/0005-no-ip-allow-list.md)
3. [OIDC login](/features/oidc-login.md)
4. [Web security](/features/web-security.md)
5. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
