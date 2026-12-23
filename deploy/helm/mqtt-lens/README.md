# mqtt-lens Helm chart

This chart installs mqtt-lens on a Kubernetes cluster. The rules are in
`specs/architecture/deployment.md`.

**The app has no security review yet.** `httpRoute.enabled` and `ingress.enabled` are `false`.
Keep them off until the review is done. To try the app before that, serve
`https://<public_host>` with a TLS proxy that only you can use, for example on your machine in
front of `kubectl port-forward`. The port-forward alone is not sufficient: the login goes back
to `https://<public_host>/auth/callback`.

The chart makes:

- a Deployment with one replica and the strategy `Recreate` (the sessions are in memory),
- a ConfigMap with `mqtt-lens.toml`,
- a Service for port 4000 and a second Service (`-metrics`) for port 9090,
- a NetworkPolicy,
- an HTTPRoute or an Ingress, only if you turn it on.

The chart never makes a Secret.

Each `kubectl` and `helm` command that contacts the cluster has `--kubeconfig <file>`. The
default context can be a different cluster. `<file>` has only the context of the correct
cluster.

## 1. Make the namespace

The pod obeys the Pod Security Standard `restricted`.

```sh
kubectl --kubeconfig <file> create namespace mqtt-lens
kubectl --kubeconfig <file> label namespace mqtt-lens pod-security.kubernetes.io/enforce=restricted
```

## 2. Make the Secret

Each key of the Secret is one file in `/run/secrets/mqtt-lens`. Write each value in a file in
an empty private folder. `secret_key_base` must have 64 bytes or more, each salt 8 bytes or
more. The client secret comes from your OIDC provider, the password from your broker.

```sh
umask 077
openssl rand -base64 64 | tr -d '\n' > secret_key_base
openssl rand -base64 32 | tr -d '\n' > signing_salt
openssl rand -base64 32 | tr -d '\n' > encryption_salt
# Put the client secret in the file oidc_client_secret and the password in mqtt_password.

kubectl --kubeconfig <file> --namespace mqtt-lens create secret generic mqtt-lens-secrets \
  --from-file=secret_key_base --from-file=signing_salt --from-file=encryption_salt \
  --from-file=oidc_client_secret --from-file=mqtt_password
```

Delete the files after that.

For an anonymous broker (see below), the Secret must have no password key. With the key, the
app does not start.

```sh
kubectl --kubeconfig <file> --namespace mqtt-lens create secret generic mqtt-lens-secrets \
  --from-file=secret_key_base --from-file=signing_salt --from-file=encryption_salt \
  --from-file=oidc_client_secret
```

A change of the Secret does not restart the pod. Run
`kubectl --kubeconfig <file> --namespace mqtt-lens rollout restart deployment` after a change.

## 3. Write the values

Write a file `values.yaml`. `existingSecret` is the name of your Secret. `config` is the text
of `mqtt-lens.toml`. It goes into a ConfigMap, so it must not have a secret value. The app
refuses an unknown key.

```yaml
existingSecret: mqtt-lens-secrets
config: |
  public_host = "mqtt-lens.example.com"
  check_origin = ["https://mqtt-lens.example.com"]
  # The pod addresses of your reverse proxy, and no other address.
  trusted_proxies = ["10.0.0.0/16"]

  [oidc]
  issuer = "https://idp.example.com/realms/example"
  client_id = "mqtt-lens"
  client_secret_file = "/run/secrets/mqtt-lens/oidc_client_secret"

  [broker]
  host = "broker.example.com"
  port = 8883
  tls = true
  username = "mqtt-lens"

  [[roles]]
  name = "read-all"
  groups = ["/mqtt-lens/readers"]
  allow = ["#"]
  deny = []
networkPolicy:
  proxyNamespace: proxy
  monitoringNamespace: monitoring
  egress:
    broker:
      - to:
          - namespaceSelector:
              matchLabels:
                kubernetes.io/metadata.name: broker
            podSelector:
              matchLabels:
                app: broker
        ports: [8883]
    oidc:
      - to:
          - ipBlock:
              cidr: 198.51.100.10/32
        ports: [443]
```

For an anonymous broker, the `[broker]` table has `anonymous = true` and no `username`:

```toml
[broker]
host = "broker.example.com"
port = 8883
tls = true
anonymous = true
```

**Risk of `anonymous = true`.** The app has no broker user of its own. Thus the broker has no
subscribe-only control for the app: an error in the app can let it publish. Use this only on a
trusted network. Keep `tls = true`. If `tls` is absent, it is `false`, and all messages go over
the network in clear text.

For a broker with a private CA, add the CA certificate to the Secret as `ca.crt` and set
`ca_file = "/run/secrets/mqtt-lens/ca.crt"` in `[broker]`.

The default memory limit is 1 GiB. If you increase `limits.byte_budget` (default 256 MiB),
increase `resources` too.

### A broker that refuses `#`

The default of `subscribe_roots` is `["#"]`. The standard access rules (`acl.conf`) of EMQX
refuse the filters `#`, `+/#` and `$SYS/#` for all clients that are not on localhost. For such
a broker, set `subscribe_roots` to the names of the top-level topics that you want to see, and
that the access rules permit. For example, for the topics below `site` and `lab`:

```toml
[broker]
host = "broker.example.com"
port = 8883
tls = true
username = "mqtt-lens"
subscribe_roots = ["site/#", "lab/#"]
```

The app does not show topics that are not below one of these entries.

If the broker refuses all entries, this is what you see:

- The log has the event `broker_subscribe_denied` with the refused entry and the reason code.
- The pod is ready, because the readiness check does not include the broker connection.
- The page shows no topics. A notice says that the broker refused the subscription.

The app then disconnects and tries again, with a delay that increases to a maximum of 60 s. If
the broker refuses only some entries, the app logs each of them and uses the other entries.

## 4. Network rules

`networkPolicy` is on by default. The pod accepts port 4000 only from `proxyNamespace` and
port 9090 only from `monitoringNamespace`. It can connect only to DNS in `kube-system` and to
the peers in `egress.broker` and `egress.oidc`.

Each egress rule has `to` (a list of NetworkPolicy peers: `namespaceSelector`, `podSelector`,
`ipBlock`) and `ports` (a list of TCP ports). Both must have one entry or more. Add a rule to
`egress.oidc` for each other origin that OIDC discovery gives (token, userinfo, JWKS).

- **A target in the same cluster.** With some CNIs, for example Cilium, an `ipBlock` rule for
  the load balancer IP of the same cluster does not match. The traffic goes to the target pods.
  Use `namespaceSelector` and `podSelector` of those pods, with the pod port. This applies to a
  broker in the cluster and to an OIDC provider behind the proxy of the cluster (use the proxy
  namespace and its pod port).
- A NetworkPolicy has no host names. If the IP addresses of a hosted provider change, the
  `ipBlock` rules must change.
- A proxy with `hostNetwork`, or a gateway that is part of the CNI, can have no namespace
  identity. Then the ingress rule does not match. Add a rule of your CNI for this traffic.

## 5. Public route (only after the security review)

The proxy must obey the reverse proxy contract in `deployment.md`. It terminates TLS, forwards
the WebSocket and has timeouts of 90 s or more.

```yaml
httpRoute:
  enabled: true
  host: mqtt-lens.example.com
  parentRefs:
    - name: public-gateway
      namespace: proxy
      sectionName: https
```

The HTTPRoute sets the request timeout to `0s` (off), so that it does not close the WebSocket.

Or use an Ingress. An Ingress has no timeout field. Set the timeout of your controller in
`ingress.annotations`.

```yaml
ingress:
  enabled: true
  host: mqtt-lens.example.com
  className: example
  tlsSecretName: mqtt-lens-tls
```

## 6. Pull and verify

The publish workflow signs the image and the chart with cosign (keyless). Do these steps
before each install and each upgrade. If one check fails, stop. Replace `0.1.0` with the
version of your release in all commands.

### The commit of the release

The workflow file of a tag comes from the commit of that tag. Thus a signature alone does not
show that the commit was reviewed. Find the commit of the tag in a clone of this repository,
and check that it is on `main`:

```sh
git fetch origin main refs/tags/v0.1.0:refs/tags/v0.1.0
git rev-parse 'v0.1.0^{commit}'
git merge-base --is-ancestor <commit> refs/remotes/origin/main && echo "on main"
```

`<commit>` is the full commit ID that `git rev-parse` shows. The last command must show
`on main`. If it does not, stop.

### The chart

```sh
helm pull oci://ghcr.io/billygrande/charts/mqtt-lens --version 0.1.0
```

`helm pull` shows the digest of the chart in the line `Digest:`, and it writes the file
`mqtt-lens-0.1.0.tgz`. Verify that digest:

```sh
cosign verify \
  --certificate-identity "https://github.com/BillyGrande/mqtt-lens/.github/workflows/publish.yml@refs/tags/v0.1.0" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --certificate-github-workflow-sha <commit> \
  ghcr.io/billygrande/charts/mqtt-lens@sha256:<chart digest>
```

### The image

The published chart has the digest of its image in `image.digest`. Read it from the file that
you pulled, then verify that digest:

```sh
helm show values ./mqtt-lens-0.1.0.tgz
cosign verify \
  --certificate-identity "https://github.com/BillyGrande/mqtt-lens/.github/workflows/publish.yml@refs/tags/v0.1.0" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --certificate-github-workflow-sha <commit> \
  ghcr.io/billygrande/mqtt-lens@sha256:<image digest>
```

Do not set `image.repository` or `image.digest` in `values.yaml`. Then the cluster pulls the
image that you verified.

## 7. Install

Install the file that you verified. Do not download the chart again, because a tag in the
registry can move.

```sh
helm install mqtt-lens ./mqtt-lens-0.1.0.tgz \
  --kubeconfig <file> --namespace mqtt-lens --values values.yaml
```

`imagePullSecrets` is for a private registry package. `nodeSelector` and `tolerations` are
optional. The image is for amd64 and arm64.

## 8. Upgrade

First pull and verify the new version: do all of section 6 with that version. Then upgrade
with the verified file.

```sh
helm upgrade mqtt-lens ./mqtt-lens-<new-version>.tgz \
  --kubeconfig <file> --namespace mqtt-lens --values values.yaml
```

The old pod stops before the new pod starts. The app is not available for a short time, and
the users log in again.

## 9. Roll back by digest

To go back to an earlier image, set its digest. `image.digest` wins over `image.tag`. First
verify the earlier image. `<earlier commit>` is the commit of the earlier tag (section 6).

```sh
git merge-base --is-ancestor <earlier commit> refs/remotes/origin/main && echo "on main"
cosign verify \
  --certificate-identity "https://github.com/BillyGrande/mqtt-lens/.github/workflows/publish.yml@refs/tags/v<earlier-version>" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --certificate-github-workflow-sha <earlier commit> \
  ghcr.io/billygrande/mqtt-lens@sha256:<earlier image digest>
```

If both checks pass, upgrade with the chart file that you verified for the current release:

```sh
helm upgrade mqtt-lens ./mqtt-lens-<version>.tgz \
  --kubeconfig <file> --namespace mqtt-lens --values values.yaml \
  --set image.digest=sha256:<earlier image digest>
```

To go back to the chart and the values of an earlier release, use
`helm history mqtt-lens --kubeconfig <file> --namespace mqtt-lens` and
`helm rollback mqtt-lens <revision> --kubeconfig <file> --namespace mqtt-lens`.
