---
type: architecture
title: Kubernetes deployment
description: Pod and release security, network policy, configuration and secrets.
status: draft
tags: [deployment, kubernetes, security]
generated:
  by: claude-sonnet-5-6
  at: 2026-12-30T11:08:08Z
x-mqttlens-source: docs/DESIGN.md §8
x-mqttlens-beads: [ml-6rc.2, ml-6rc.1.12, ml-mna.7, ml-mna.7.2, ml-mna.7.8, ml-mna.7.9, ml-mna.8, ml-mna.2, ml-mna.10, ml-afc.12, ml-muf, ml-afc.11, ml-40j.3, ml-40j.2, ml-627.2, ml-627.3, ml-40j.7, ml-4by, ml-40j.8, ml-40j.9, ml-40j.10, ml-40j.11, ml-wwz, ml-bf6, ml-40j.19, ml-gz8, ml-40j.21, ml-orl.3, ml-orl.16]
---

# Kubernetes

## Pod and release security

- `mix release`, built in a pinned `hexpm/elixir` builder image.
- Runtime image: a pinned minimal Debian slim (or Wolfi) image with only libc, `libcrypto`,
  CA certificates and `/bin/sh` (the release start scripts need it). No package manager in the final image where possible.
- **Erlang distribution off:** `RELEASE_DISTRIBUTION=none`. No EPMD, no distribution port,
  no cookie, no `remote` console. (T15)
- **Fixed port table** (as built, ml-4by, PR #136): `rel/env.sh.eex` sets `ERL_MAX_PORTS` to
  65536 if the environment does not set it. The BEAM sizes its port table from the open-file
  limit. Some nodes set that limit to about 1 billion. Then the table needs more memory than
  the container has, and the VM is OOMKilled at start with no log line. 65536 ports are far
  above the connections, files and sockets of the app.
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
  This is the reference deployment. Another reverse proxy is correct if it obeys the
  [reverse proxy contract](#reverse-proxy-contract).
- No IP allow-list (decision [D2](/decisions/0005-no-ip-allow-list.md)): the app is public from the first deployment. A Traefik
  rate-limit middleware is still recommended in front of `/auth/*`.
- Because there is no allow-list, the security review ([MVP plan](/architecture/mvp-plan.md) step 7) is a hard gate before
  the first public route exists. There is one owner exception, for the first deployment
  ([owner decisions of 2026-12-23](#owner-decisions-of-2026-12-23-first-deployment)).

## Reverse proxy contract

The app has no rule for one specific proxy product. The app is correct behind each reverse
proxy that obeys all rules in this section. Traefik is only the reference deployment
([network](#network)).

| # | Rule | Reason |
|---|---|---|
| P1 | The proxy terminates TLS for the public host. The proxy sends plain HTTP to port 4000 of the pod, on the cluster network only. | The app has no TLS listener. The browser sees only `https://` and `wss://`. |
| P2 | The proxy forwards a WebSocket upgrade on `/live/websocket`. It keeps the `Upgrade` and `Connection` request headers, and it forwards the upgrade to port 4000 with HTTP/1.1. | LiveView needs the WebSocket. Long-poll is off ([web security](/features/web-security.md), "Request limits"), so a proxy that drops the upgrade gives no live updates. |
| P3 | The proxy keeps the `Origin` request header unchanged. It does not remove, add or rewrite it. | `check_origin` compares `Origin` with the exact `https://` origin (T9, [web security](/features/web-security.md)). |
| P4 | The proxy appends the address of its TCP peer at the right end of `X-Forwarded-For`. The proxy pod addresses are in `trusted_proxies`, and no other address is. | The app reads `X-Forwarded-For` only from a peer in `trusted_proxies`. The full client IP rule is in [web security](/features/web-security.md), "Request limits". A wrong value gives a wrong client IP for the per-client limit (T2). |
| P5 | The idle timeout and the read timeout of the proxy for `/live/websocket` are 90 s or more. The proxy does not buffer WebSocket frames. | The Phoenix client sends a heartbeat each 30 s. The server closes a socket with no heartbeat after 60 s. A proxy limit below 60 s closes healthy sockets. 90 s gives a margin of one heartbeat. |
| P6 | The public route has no path to port 9090. `/healthz`, `/readyz` and `/metrics` are not in the public route. | These paths are on `OpsEndpoint`, port 9090 only ([routes](/features/routes.md)). The NetworkPolicy also blocks port 9090 from the proxy. |
| P7 | Recommended, not required: a rate limit in the proxy in front of `/auth/*`. | An extra layer. The app limit per client is the control (T2, [no IP allow-list](/decisions/0005-no-ip-allow-list.md)). |

The security review ([MVP plan](/architecture/mvp-plan.md) step 7) checks P1 to P6 on the
deployment before the first public route exists. With the owner exception of 2026-12-23, the
public route of the first deployment exists before this check.

## Configuration and secrets

- Non-secret config: a ConfigMap with `mqtt-lens.toml` (roles, broker host, broker `client_id`,
  limits, public host, trusted proxy CIDRs). The `client_id` is not a secret.
- Trusted proxies (owner decision 2026-12-09, D9): the top-level key `trusted_proxies` is a
  list of CIDR strings of the reverse proxies that the app trusts for `X-Forwarded-For`.
  The default is `[]` (trust no proxy). A bad value stops startup. Details: "Request limits"
  in [web security](/features/web-security.md). As built (ml-afc.11): `config/runtime.exs`
  puts the checked list in the app env key `:trusted_proxies`.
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
  `[broker]` table is required, and there is no prod default or skip for it. The `:broker` value holds the password as a 0-arity function;
  the release reboot concern is open (ml-mna.2.1). The fixture `test/support/image/mqtt-lens.toml` has a `[broker]` table with
  `anonymous` not set, and `test/support/image/secrets/mqtt_password` has an example value.
- As built (ml-mna.10, ml-orl.3): `config/runtime.exs` calls `MqttLens.Config.Startup.load!/2`. It
  runs the five loaders (`Config`, `Config.Oidc`, `Config.Broker`, `Config.Publish`,
  `Config.Limits`) and raises one
  `MqttLens.Config.Error` with all their errors, each one time.
- As built (ml-mna.10): the settings file, the secret files and `oidc.client_secret_file` must
  be a regular file, or a symlink to one, of at most 1 MiB. Another file stops startup. The CA
  file `broker.ca_file` has the same limit, but the app reads it only at connect time: a bad
  CA file is a connect error (`tls_error`), not a startup error (open, ml-mna.10.1).
- As built (ml-orl.3, PR #195): the `[publish]` table of `mqtt-lens.toml` and the secret file
  `mqtt_publish_password` are optional. **A release does not start with `enabled = true`**,
  because the page of sending is not built and the code has a stop (P2.7). Do not set it, and do not add the secret: the app reads it only
  with `enabled = true`. A table with `enabled = false` starts, and it turns the `publish` lists
  of the roles off. The keys and the checks are in [publish](/features/publish.md), section 2.
  The result is in the app env key `:publish`.
- Settings file syntax (ml-wwz): a `#` outside a string after a value starts a comment to the
  end of the line, as in TOML. Thus `deny = ["secret/"]#"]` gives the one filter `secret/`.
  A key `roles` before the first `[[roles]]` header, also with an empty list, is refused.
- Role names and groups ([authorization](/features/authorization.md)): a name or a group with
  a character of the display escape set for topic names stops the start (ml-gz8, PR #182).
  The set has the control characters and all code points of the invisible set
  ([web security](/features/web-security.md), "Escape rule and cut rule"), for example U+200C,
  U+200D and the variation selector U+FE0F, which some scripts and emoji use.
- The `http://` issuer rule has one exception: `insecure_http_issuer = true` **and** an
  `http://` issuer. This exception is for test and development only. Never use it in
  production. A production config never sets the key. With an `https://` issuer, the key does
  not change the `https://` rule. Details: "Test and development exception: http issuer" in
  [OIDC login](/features/oidc-login.md).

## Image and chart contract

This is the contract between the publish workflow (ml-40j.2), the chart (ml-627.2) and the kind
test (ml-627.3). The method and its reasons are in
[decision 0015](/decisions/0015-deployment-method.md). The publish workflow and the chart are
built ([chart as built](#chart-as-built-ml-6272-pr-133)), and so is the kind test
([tests](/architecture/testing.md), "Kind install test").

| Item | Value |
|---|---|
| Image | `ghcr.io/billygrande/mqtt-lens` |
| Image tag | The version with no `v`, for example `0.1.0`. No `latest` tag. |
| Chart source | `deploy/helm/mqtt-lens`, chart name `mqtt-lens` |
| Published chart | `oci://ghcr.io/billygrande/charts/mqtt-lens` |
| Chart version | Chart version = `appVersion` = the version with no `v` |

| Chart value | Default | Rule |
|---|---|---|
| `image.repository` | `ghcr.io/billygrande/mqtt-lens` | The image with no tag. |
| `image.tag` | `""` | If it is empty, the chart uses `appVersion`. |
| `image.digest` | `""` in this repo | If it is set, the pod uses `repository@digest`, and the tag has no effect. The published chart has the digest of the published image. |
| `existingSecret` | none, required | The name of a Secret that the user makes. The chart mounts it at `/run/secrets/mqtt-lens`. **The chart never makes a Secret.** |
| `config` | none, required | The text of `mqtt-lens.toml`. The chart puts it in a ConfigMap and mounts it at `/etc/mqtt-lens`. It must not hold a secret. |
| `httpRoute.enabled` | `false` | No public route by default. |
| `ingress.enabled` | `false` | No public route by default. |

The default `false` is not a control, because a user can set `true`. The gate for a public route
is the M8 security review. No tool enforces this gate: the owner obeys it.

## Chart as built (ml-627.2, PR #133)

The chart is in `deploy/helm/mqtt-lens`. Its README gives the install steps.

### Other values

| Value | Default | Rule |
|---|---|---|
| `imagePullSecrets` | `[]` | A list of `{name}`, for a private package. |
| `resources` | requests `100m` and `512Mi`, limits `1` CPU and `1Gi` | The memory limit must agree with `limits.byte_budget` in `config`. |
| `nodeSelector`, `tolerations` | empty | Optional. |
| `networkPolicy.enabled` | `true` | With `false`, `NOTES.txt` gives a warning. |
| `networkPolicy.proxyNamespace` | `""`, required when enabled | The only namespace that can connect to port 4000. |
| `networkPolicy.monitoringNamespace` | `""`, required when enabled | The only namespace that can connect to port 9090. |
| `networkPolicy.egress.broker`, `networkPolicy.egress.oidc` | `[]`, each required when enabled | A list of `{to, ports}`. `to` has NetworkPolicy peers (`namespaceSelector`, `podSelector`, `ipBlock`). `ports` has TCP ports. |
| `httpRoute.host`, `httpRoute.parentRefs` | empty, both required when `httpRoute.enabled` | A parent has `name`, and optionally `namespace`, `sectionName` and `port`. |
| `ingress.host` | `""`, required when `ingress.enabled` | |
| `ingress.className`, `ingress.annotations`, `ingress.tlsSecretName` | empty | Optional. |

`values.schema.json` refuses an unknown key and a wrong type. The render fails with a message
if `existingSecret`, `config` or a required network value is missing.

### Objects and choices

- **Deployment:** `replicas: 1` is fixed in the template and is not a value. The strategy is
  `Recreate`, so two pods never run at the same time: the sessions are in memory.
- **Pod:** UID, GID and `fsGroup` 65532, seccomp `RuntimeDefault`, no service account token,
  `enableServiceLinks: false`, read-only root filesystem, no privilege, all capabilities dropped.
- **Writable path:** an `emptyDir` of 64 MiB at `/app/tmp`, and `RELEASE_TMP=/app/tmp`. The
  release writes a copy of `sys.config` there at each start. There is no `emptyDir` at `/tmp`.
- **Environment:** `PHX_SERVER=true`.
- **Probes** on port 9090: startup and liveness use `/healthz`, readiness uses `/readyz`.
  `/readyz` checks only OIDC, not the broker: it gives 503 until the provider worker has a
  checked discovery document. Only readiness uses it, so a failure of the OIDC provider does
  not restart the pod.
- **Config:** the ConfigMap key is `mqtt-lens.toml`. The pod template has a checksum of `config`,
  so a change of `config` restarts the pod. A change of the Secret does not.
- **Services:** port 4000 has a Service. Port 9090 has a second Service with the suffix
  `-metrics`. Thus a public route cannot reach port 9090.
- **NetworkPolicy:** ingress as in the value table. Egress: DNS (UDP and TCP port 53) **only to
  pods in the namespace `kube-system`**, then the `broker` and `oidc` rules.
- **HTTPRoute:** one rule, path prefix `/`, to port 4000. It sets `timeouts.request: 0s` (no
  request timeout), so that the timeout does not close the WebSocket.
- **Ingress:** path `/` to port 4000. An Ingress has no timeout field. The owner sets the timeout
  of the controller in `ingress.annotations` (rule P5).
- The chart makes no Secret and no namespace.

### Checks

- `test/scripts/helm_chart_test.exs` is part of `make check`.
- `make chart` (`scripts/ci/chart.sh`) runs `helm lint --strict`, `helm template` and
  `kubeconform` for the three examples in `ci/` (default, HTTPRoute, Ingress). The `kubeconform`
  version and SHA-256, and the schema commits, are fixed. The schemas are for Kubernetes 1.33.0.
- `.github/workflows/chart.yml` runs `make chart` for each pull request and each push to `main`,
  with `contents: read` and no secrets.
- These checks do not install the chart. The kind test (`make kind`, `kind.yml`, ml-627.3,
  PR #141) installs it on a throwaway kind cluster
  ([tests](/architecture/testing.md), "Kind install test").

## Owner decisions of 2026-12-23 (first deployment)

The owner made these decisions on 2026-12-23. The specs do not name the cluster, the realm or a
host.

1. The owner named the target cluster of the first deployment.
2. The broker of that cluster must not change. The app connects as an anonymous subscriber
   (`anonymous = true`, [decision 0014](/decisions/0014-anonymous-broker-opt-in.md)).
3. **Owner exception:** a public route is permitted before the M8 security review, for this
   deployment. This is an exception to the M8 gate (epic ml-627) and to
   [decision 0005](/decisions/0005-no-ip-allow-list.md).
4. The app can read all topics.
5. The owner selected the login realm.
6. The owner told the main session to install the app on the named cluster. This is an exception
   to the rule that only the owner does the deployment steps. The owner still makes the tag.

**Risk:** the public app has no security review yet. It reads all topics of the broker, and an
anonymous broker access has no subscribe-only control (T19). An error in the login or in the
authorization can show all topics to a person on the internet.

The M8 security review still comes. M8 stays open. The exception is not a general rule: it does
not apply to another deployment or another cluster.

## First deployment (owner steps)

The owner does these steps. An agent does not do them, except on a direct instruction of the
owner. On 2026-12-23 the owner told the main session to install the app on the cluster that the
owner named ([owner decisions](#owner-decisions-of-2026-12-23-first-deployment)). A role agent
never does them. An agent never makes the tag. The namespace `mqtt-lens`, the file
`values.yaml` and the version `0.1.0` are examples.

**Name the cluster in each command.** The default context of a machine can be a different
cluster. Each command to the cluster has `--kubeconfig <file>`. That file has only the context of
the correct cluster.

1. **Check the cluster.** The CNI must enforce NetworkPolicy. If it does not, the policies of
   this page have no effect and give no error.
   ```
   kubectl --kubeconfig <file> config current-context
   kubectl --kubeconfig <file> get nodes
   ```
2. **Publish.** Do the release steps in
   [environments, release and maintain](/process/environments-release-maintain.md). Wait until
   the workflow passes.
3. **Check the visibility** of the two GHCR packages (image and chart). If the image package is
   private, the cluster cannot pull it without a pull secret (concern 6).
4. **Make the namespace** with the Pod Security label.
   ```
   kubectl --kubeconfig <file> create namespace mqtt-lens
   kubectl --kubeconfig <file> label namespace mqtt-lens pod-security.kubernetes.io/enforce=restricted
   ```
5. **Make the Secret** from files. Do not put a value on the command line, because it stays in
   the shell history. The Secret has these entries:

   | Entry | Rule |
   |---|---|
   | `secret_key_base`, `signing_salt`, `encryption_salt` | Random values, different for each deployment. |
   | `oidc_client_secret` | The name must agree with `client_secret_file` in `mqtt-lens.toml`. |
   | `mqtt_password` | Do not add it if `anonymous = true` ([configuration and secrets](#configuration-and-secrets)). |
   | `mqtt_publish_password` | Optional. Do not add it now: a release does not start with `publish.enabled = true`. |

   ```
   kubectl --kubeconfig <file> --namespace mqtt-lens create secret generic mqtt-lens --from-file=<directory>
   ```
   The directory has only these files, and it is not in a git repo. Remove it after this step. An
   other secret source, for example External Secrets, can replace this step.
6. **Write `values.yaml`** in the deployment repo: `existingSecret`, `config`, the namespaces
   and the egress values. Do not set `image.repository` or `image.digest`. Do not set
   `insecure_http_issuer`. Commit the file and the selected chart version.
7. **Pull and verify** (chart README, section 6). First find the commit of the tag and check
   that it is on `main`. `<commit>` is the full ID that `git rev-parse` shows. The last
   command must show `on main`.
   ```
   git fetch origin main refs/tags/v0.1.0:refs/tags/v0.1.0
   git rev-parse 'v0.1.0^{commit}'
   git merge-base --is-ancestor <commit> refs/remotes/origin/main && echo "on main"
   ```
   Then pull the chart. `helm pull` shows the digest of the chart. `helm show values` shows
   `image.digest`. Run `cosign verify` for the chart and for the image. If one check fails, stop.
   ```
   helm pull oci://ghcr.io/billygrande/charts/mqtt-lens --version 0.1.0
   helm show values ./mqtt-lens-0.1.0.tgz
   cosign verify <name>@<digest> \
     --certificate-identity https://github.com/BillyGrande/mqtt-lens/.github/workflows/publish.yml@refs/tags/v0.1.0 \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com \
     --certificate-github-workflow-sha <commit>
   ```
   `<name>` is `ghcr.io/billygrande/charts/mqtt-lens` for the chart and
   `ghcr.io/billygrande/mqtt-lens` for the image.
8. **Install the verified file**, not a new download.
   ```
   helm upgrade --install mqtt-lens ./mqtt-lens-0.1.0.tgz \
     --kubeconfig <file> --namespace mqtt-lens --values values.yaml --wait
   ```
9. **Check the result.** The pod is ready. Its image is `repository@digest` with the digest of
   step 7. The NetworkPolicies are there. There is no Ingress and no HTTPRoute.
   ```
   kubectl --kubeconfig <file> --namespace mqtt-lens get pods,networkpolicy,ingress
   kubectl --kubeconfig <file> --namespace mqtt-lens get pods -o jsonpath='{.items[*].spec.containers[*].image}'
   ```
   If the cluster has the Gateway API, also look at `httproute`.
10. **Test the rollback** ([rollback by digest](#rollback-by-digest)). This needs a second
    published version.
11. **Only after the M8 security review passes** (or, for the first deployment, with the owner
    exception of 2026-12-23): make the public route. Obey the
    [reverse proxy contract](#reverse-proxy-contract), and put the addresses of the proxy pods in
    `trusted_proxies`. Set `httpRoute.enabled` or `ingress.enabled` to `true`. Then do steps 8
    and 9 again. Now the route is there. Test the login, the topic tree and the live updates.

For the first deployment, the owner exception permits steps 1 to 11 before M8. For each other
deployment, it is an open question if steps 1 to 10 are permitted before M8 (concern 4).

**Upgrade:** do steps 6 to 9 with the new version. If only the Secret changes, Helm finds no
change, and the pod does not read the new values. Then restart the pod by hand
(`kubectl rollout restart`).

An upgrade and a rollback stop the one pod before the new pod starts. There is a short time with
no service. The sessions are in memory, so each user must log in again.

## Rollback by digest

Each published chart version holds one image digest. Thus an earlier Helm revision also has the
earlier digest. A rollback does not use a tag, and it does not need a new build.

**Normal rollback: an earlier revision.** This sets back the chart, the values, the config and
the image digest.

1. Find the last good revision and go back to it.
   ```
   helm history mqtt-lens --kubeconfig <file> --namespace mqtt-lens
   helm rollback mqtt-lens <revision> --kubeconfig <file> --namespace mqtt-lens --wait
   ```
2. Do the check of step 9 above. The pod has the digest of the last good version.
3. Set the deployment repo back to the same chart version and values. If you do not do this, the
   next `helm upgrade` can install the bad version again.

**Image only.** Use this if the chart and the config must stay. Do the checks of step 7 for the
earlier tag: its commit is on `main`, and `cosign verify` of the earlier digest passes with
that commit. Then set `image.digest` to it in `values.yaml`, and do steps 8 and 9 above. Remove
`image.digest` from `values.yaml` at the next upgrade. If it stays there, it replaces the digest
of each new chart, and the old image continues to run with no error.

Limits:

- A rollback does not set back the Secret, because the chart does not own it.
- The earlier image must still be in GHCR. Do not delete a published version that a deployment
  can go back to.
- The kind test (ml-627.3) checks an upgrade to a second digest and `helm rollback`. The owner
  also tests the rollback on the real cluster before the first public route.

# Concerns and open questions

1. **Egress to a host name.** A Kubernetes NetworkPolicy allows IP blocks, not host names. The
   issuer host of a hosted OIDC provider can change its IP addresses. Open: does the deployment
   use a CNI with DNS-based egress rules, or an egress proxy? This is a deployment choice.

2. **Proxy timeout value (P5).** The architect chose 90 s (60 s server timeout plus one
   30 s heartbeat). Open for the owner: confirm 90 s, or give an other value. The value
   depends on the Phoenix socket `timeout` (default 60 s). If the app changes that timeout,
   P5 must change too.
3. **WebSocket over HTTP/2 (RFC 8441).** P2 asks for HTTP/1.1 to port 4000. This spec does
   not say if Bandit accepts an extended CONNECT on HTTP/2. A proxy that can send only HTTP/2
   to the backend is out of scope until a test shows that it works.
4. **Private install before M8.** For the first deployment, the owner exception of 2026-12-23
   permits a public route before M8, so this question is closed for that deployment. It stays
   open for each other deployment. A private install has no HTTPRoute
   and no Ingress. The M8 gate is for a public route, so its text does not refuse a private
   install. But [decision 0005](/decisions/0005-no-ip-allow-list.md) says that the app is public
   from the first deployment, so it does not plan one. Options:
   - **A. Not permitted.** Before M8 passes, only the kind test runs. Risk: the first real
     install and the first public route come at the same time, and there is no time before the
     route for the rollback test on the real cluster.
   - **B. Permitted, with no route.** Steps 1 to 10 are possible before M8. They show the pull by
     digest, the restricted pod, the NetworkPolicies, the broker connection and the rollback.
     They do not show a login: the login goes back to `https://` on the public host, and the
     session cookie is `Secure`, so `kubectl port-forward` alone is not sufficient. Risk: code
     with no security review has the broker password and the OIDC client secret, and reads real
     topics.
   - **C. Permitted, with a route that only a private network can reach.** This also permits a
     login test. Risk: the chart cannot tell a private Gateway from a public Gateway, so one
     wrong setting makes the app public.

   The architect proposes B, with a broker user and an OIDC client that are only for this
   install. Until the owner decides, option A applies (not to the first deployment).
5. **Check of P1 to P6 before the route.** This page says that the security review checks P1 to
   P6 on the deployment before the first public route exists. The check needs a proxy with a
   route. With option A or B of concern 4 there is no such route. Open: does the review check P1
   to P6 on a kind cluster, or on a private route (option C)? For the first deployment, the
   route exists before the review (owner exception of 2026-12-23). The M8 rollback rehearsal is
   also not done before the route, if the owner does not do it in step 10.
6. **Visibility of the GHCR packages.** A new package can be private after the first publish. The
   owner makes it public by hand, or the cluster uses a pull secret (chart value
   `imagePullSecrets`). Proposal: public packages, because the repo is public. The owner
   reads the GitHub documentation first, because the change is possibly not reversible.
7. **Which cluster.** The specs do not name the cluster, and they must not. The default context
   of a development machine can be a cluster that has no relation to this project. The owner
   selects the cluster and its kubeconfig file before step 1. For the first deployment the owner
   named it on 2026-12-23.
8. **DNS egress.** The chart permits DNS only to pods in `kube-system`. A cluster with a
   node-local DNS cache, or with its DNS in another namespace, can block the DNS queries. No test
   covers this: the kind test has its DNS in `kube-system`. The chart has no value for a different DNS peer.
9. **README and `port-forward` (closed, ml-627.3, PR #141).** The chart README now says to
   serve `https://<public_host>` with a TLS proxy that only the user can use, for example in
   front of `kubectl port-forward`. The port-forward alone is not sufficient: the login goes
   back to `https://<public_host>/auth/callback`. The kind test checks this redirect.

# Citations

1. [Threat model](/architecture/threat-model.md)
2. [No IP allow-list](/decisions/0005-no-ip-allow-list.md)
3. [OIDC login](/features/oidc-login.md)
4. [Web security](/features/web-security.md)
5. [Broker and provider agnostic, publish-ready roles](/decisions/0013-broker-and-provider-agnostic.md)
6. [Routes](/features/routes.md)
7. [Deployment method](/decisions/0015-deployment-method.md)
8. [Supply chain](/architecture/supply-chain.md)
9. [Environments, release and maintain](/process/environments-release-maintain.md)
