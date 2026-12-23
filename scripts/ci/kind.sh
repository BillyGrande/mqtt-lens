#!/usr/bin/env bash
# Install test of the image and the Helm chart on a throwaway kind cluster, with EMQX and
# Keycloak. Used by `make kind` and CI. Needs Docker, kubectl, helm, openssl, curl and Node.
#
# The script has its own kubeconfig file in a temporary folder. It never reads or changes the
# kubeconfig of the caller. It removes only the cluster that it made. It pushes nothing.
set -euo pipefail

cd "$(dirname "$0")/../.."
root="$PWD"
files="$root/deploy/kind"
chart="$root/deploy/helm/mqtt-lens"

kind_version=v0.33.0
kind_sha256_amd64="aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d"
kind_sha256_arm64="20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2"

# The name of the image in the chart. No image goes to or comes from this registry.
repository=ghcr.io/billygrande/mqtt-lens

fail() {
  echo "kind: FAIL: $*" >&2
  exit 1
}

step() {
  echo "kind: $*"
}

for tool in docker kubectl helm openssl curl node npm sha256sum; do
  command -v "$tool" >/dev/null || fail "$tool is not installed"
done

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64 | Linux/amd64)
    arch=amd64
    sum="$kind_sha256_amd64"
    ;;
  Linux/aarch64 | Linux/arm64)
    arch=arm64
    sum="$kind_sha256_arm64"
    ;;
  *) fail "unsupported platform $(uname -s)/$(uname -m)" ;;
esac

cluster="mqtt-lens-kind-$$-$RANDOM"
tmp="$(mktemp -d)"
kubeconfig="$tmp/kubeconfig"
kind="$tmp/kind"
created=0
creating=0
interrupted=0
forwards=()

# kubectl and helm keep their cache and configuration in the temporary folder.
export KUBECACHEDIR="$tmp/kube-cache"
export KUBERC=off
export HELM_CACHE_HOME="$tmp/helm/cache"
export HELM_CONFIG_HOME="$tmp/helm/config"
export HELM_DATA_HOME="$tmp/helm/data"

k() { kubectl --kubeconfig "$kubeconfig" "$@"; }
h() { helm --kubeconfig "$kubeconfig" "$@"; }

diagnostics() {
  # No Secret and no describe output: only states, events and the log of the app.
  echo "kind: state of the cluster after the error" >&2
  k get pods --all-namespaces >&2 || true
  k --namespace mqtt-lens get events --sort-by=.lastTimestamp >&2 || true
  k --namespace mqtt-lens logs deployment/mqtt-lens --tail=60 >&2 || true
}

cleanup() {
  local rc=$?
  set +e
  if [ "${#forwards[@]}" -gt 0 ]; then kill "${forwards[@]}" 2>/dev/null; fi
  if [ "$rc" -ne 0 ] && [ "$created" = 1 ]; then diagnostics; fi
  # After a signal during the create, the cluster with this new name is also ours.
  if [ "$created" = 1 ] || { [ "$creating" = 1 ] && [ "$interrupted" = 1 ]; }; then
    "$kind" delete cluster --name "$cluster" --kubeconfig "$kubeconfig" >&2 ||
      echo "kind: remove the cluster by hand: $cluster" >&2
  fi
  rm -rf "$tmp"
  exit "$rc"
}
trap cleanup EXIT
trap 'interrupted=1; exit 130' INT TERM HUP

# retry ATTEMPTS COMMAND...
retry() {
  local attempts="$1" i
  shift
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then return 0; fi
    sleep 3
  done
  return 1
}

# True when exactly one app pod is ready, asks for the digest $1 and runs that image. The
# imageID in the pod status is not sufficient: for a loaded image it can be the name of the
# load archive. So the node compares the image of the container with the image of the digest.
pod_runs() {
  local out ready id image want got
  out="$(k --namespace mqtt-lens get pods --selector app.kubernetes.io/instance=mqtt-lens \
    --output 'jsonpath={range .items[*]}{.status.containerStatuses[0].ready} {.status.containerStatuses[0].containerID} {.spec.containers[0].image}{"\n"}{end}')" ||
    return 1
  [ "$(printf '%s\n' "$out" | grep -c .)" = 1 ] || return 1
  read -r ready id image <<<"$out"
  [ "$ready" = true ] && [ "$image" = "$repository@$1" ] || return 1
  want="$(docker exec "$node" crictl inspecti --output go-template \
    --template '{{.status.id}}' "$image")" || return 1
  got="$(docker exec "$node" crictl inspect --output go-template \
    --template '{{.status.imageId}}' "${id#containerd://}")" || return 1
  [ -n "$want" ] && [ "$got" = "$want" ]
}

wait_pod() {
  retry 80 pod_runs "$1" || fail "no ready pod with the image $1"
  step "ready pod with the image $1"
}

app_pod() {
  k --namespace mqtt-lens get pods --selector app.kubernetes.io/instance=mqtt-lens \
    --output 'jsonpath={.items[0].metadata.name}'
}

# True when the broker in the deployment $1 has the session of the app. `emqx ctl` of EMQX
# 6.2 ends with status 1 when it lists a client, so the output decides. An output that is not
# a client list is an error, not "no client".
broker_has_app() {
  local out
  out="$(k --namespace broker exec "deployment/$1" -- emqx ctl clients list 2>&1)" || true
  [[ "$out" == *"Client("* || "$out" == *"No clients."* ]] ||
    fail "no client list from the broker $1: $out"
  grep -q '^Client(mqtt-lens-kind,.* connected=true' <<<"$out"
}

# Prints "open", "timeout" or "refused". An exec that does not work is an error.
# probe NAMESPACE POD HOST PORT
probe() {
  local out
  out="$(k --namespace "$1" exec "$2" -- bash -c \
    'timeout 5 bash -c "exec 3<>/dev/tcp/$0/$1" 2>/dev/null; rc=$?
     case $rc in 0) echo open ;; 124) echo timeout ;; *) echo refused ;; esac' "$3" "$4")" ||
    fail "the probe in $1/$2 did not run"
  case "$out" in
    open | timeout | refused) echo "$out" ;;
    *) fail "the probe in $1/$2 gave no result" ;;
  esac
}

is() {
  local want="$1" got
  shift
  got="$(probe "$@")"
  [ "$got" = "$want" ]
}

# expect RESULT NAMESPACE POD HOST PORT
expect() {
  retry 10 is "$@" || fail "from $2/$3 to $4:$5: expected $1, got $(probe "${@:2}")"
  step "from $2/$3 to $4:$5: $1"
}

# Starts a port-forward and sets $port. forward NAMESPACE TARGET REMOTE_PORT
forward() {
  local log="$tmp/forward-${#forwards[@]}.log"
  kubectl --kubeconfig "$kubeconfig" --namespace "$1" port-forward "$2" ":$3" >"$log" 2>&1 &
  forwards+=("$!")
  forwarded() {
    port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$log" | head -n 1)"
    [ -n "$port" ]
  }
  retry 20 forwarded || fail "no port-forward to $1/$2"
}

# --- the kind binary ---------------------------------------------------------------------

step "download kind $kind_version"
curl -fsSL --proto '=https' --retry 3 --max-time 300 -o "$kind" \
  "https://github.com/kubernetes-sigs/kind/releases/download/$kind_version/kind-linux-$arch"
echo "$sum  $kind" | sha256sum --check --status || fail "the SHA-256 of the kind download is wrong"
chmod 0700 "$kind"

# --- the images of the app ----------------------------------------------------------------

step "build the image two times (the second one has an other digest)"
docker build --tag mqtt-lens-kind:first "$root"
docker build --label mqtt-lens.kind=second --tag mqtt-lens-kind:second "$root"

# --- the cluster --------------------------------------------------------------------------

clusters="$("$kind" get clusters)"
if grep -qxF "$cluster" <<<"$clusters"; then fail "the cluster $cluster is there before the test"; fi
creating=1
"$kind" create cluster --name "$cluster" --kubeconfig "$kubeconfig" --config "$files/kind-config.yaml" --wait 180s
created=1

# --- Pod Security -------------------------------------------------------------------------

k apply --filename "$files/namespaces.yaml"
level="$(k get namespace mqtt-lens --output 'jsonpath={.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
[ "$level" = restricted ] || fail "the namespace mqtt-lens is not restricted"
if denied="$(k apply --dry-run=server --filename "$files/privileged.yaml" 2>&1)"; then
  fail "control: the API permits a privileged pod in mqtt-lens"
fi
[[ "$denied" == *PodSecurity* ]] || fail "control: the privileged pod failed for an other reason: $denied"
step "Pod Security restricted refuses a privileged pod"

# --- load the images and give each a digest reference -------------------------------------

"$kind" load docker-image mqtt-lens-kind:first mqtt-lens-kind:second --name "$cluster"
node="$cluster-control-plane"

# Prints the digest of a loaded image and adds the name repository@digest in containerd.
digest_of() {
  local source="docker.io/library/mqtt-lens-kind:$1" digest
  digest="$(docker exec "$node" ctr --namespace=k8s.io images list "name==$source" |
    awk 'NR == 2 { print $3 }')"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "no digest for $source"
  docker exec "$node" ctr --namespace=k8s.io images tag --force "$source" "$repository@$digest" >/dev/null
  echo "$digest"
}

first="$(digest_of first)"
second="$(digest_of second)"
[ "$first" != "$second" ] || fail "the two images have the same digest"

# --- demo secrets, made at run time -------------------------------------------------------

secrets="$tmp/secrets"
mkdir -m 0700 "$secrets"
(
  umask 077
  openssl rand -hex 64 >"$secrets/secret_key_base"
  openssl rand -hex 32 >"$secrets/signing_salt"
  openssl rand -hex 32 >"$secrets/encryption_salt"
  openssl rand -hex 32 >"$secrets/oidc_client_secret"
  openssl rand -hex 24 | tr -d '\n' >"$secrets/mqtt_password"
  openssl rand -hex 24 | tr -d '\n' >"$secrets/publisher"
  openssl rand -hex 24 | tr -d '\n' >"$secrets/user"
  printf 'user_id,password,is_superuser\nmqtt-lens,%s,false\ntest-publisher,%s,false\n' \
    "$(<"$secrets/mqtt_password")" "$(<"$secrets/publisher")" >"$secrets/users-bootstrap.csv"
  realm="$(<"$files/realm.json")"
  realm="${realm//@CLIENT_SECRET@/$(<"$secrets/oidc_client_secret")}"
  realm="${realm//@USER_PASSWORD@/$(<"$secrets/user")}"
  printf '%s\n' "$realm" >"$secrets/realm.json"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=mqtt-lens.example.com \
    -addext subjectAltName=DNS:mqtt-lens.example.com \
    -keyout "$secrets/tls.key" -out "$secrets/tls.crt" 2>/dev/null
)

anonymous=(
  --from-file=secret_key_base="$secrets/secret_key_base"
  --from-file=signing_salt="$secrets/signing_salt"
  --from-file=encryption_salt="$secrets/encryption_salt"
  --from-file=oidc_client_secret="$secrets/oidc_client_secret"
)
k --namespace mqtt-lens create secret generic mqtt-lens-anonymous "${anonymous[@]}"
k --namespace mqtt-lens create secret generic mqtt-lens-secrets "${anonymous[@]}" \
  --from-file=mqtt_password="$secrets/mqtt_password"
k --namespace broker create secret generic emqx-users --from-file="$secrets/users-bootstrap.csv"
k --namespace broker create secret generic publisher --from-file=password="$secrets/publisher"
k --namespace broker create configmap emqx-acl --from-file="$files/acl.conf"
k --namespace idp create secret generic keycloak-realm --from-file="$secrets/realm.json"
k --namespace proxy create secret tls proxy-tls --cert="$secrets/tls.crt" --key="$secrets/tls.key"
k --namespace proxy create configmap proxy --from-file="$files/nginx.conf"

# --- EMQX, Keycloak and the probes --------------------------------------------------------

step "start EMQX, Keycloak and the probe pods"
k apply --filename "$files/emqx.yaml" --filename "$files/keycloak.yaml" --filename "$files/probes.yaml"
k --namespace broker rollout status deployment/emqx --timeout=600s
k --namespace broker rollout status deployment/emqx-anon --timeout=600s
k --namespace idp rollout status deployment/keycloak --timeout=600s
for namespace in proxy monitoring other; do
  k --namespace "$namespace" wait --for=condition=Ready pod/probe --timeout=300s
done
k --namespace broker wait --for=condition=Ready pod/publisher --timeout=300s

# --- install ------------------------------------------------------------------------------

step "helm install with the first digest"
h install mqtt-lens "$chart" --namespace mqtt-lens --values "$files/values.yaml" \
  --set image.digest="$first"
wait_pod "$first"
retry 20 broker_has_app emqx || fail "the app has no connection to the broker"
step "the app is connected to the broker"
k apply --filename "$files/proxy.yaml"
k --namespace proxy rollout status deployment/proxy --timeout=300s

# --- read-only root filesystem ------------------------------------------------------------

pod="$(app_pod)"
written="$(k --namespace mqtt-lens exec "$pod" -- bash -c '
  for f in /probe /app/probe /app/tmp/probe; do
    if (: >"$f") 2>/dev/null; then echo "$f=written"; else echo "$f=refused"; fi
  done')"
[ "$written" = $'/probe=refused\n/app/probe=refused\n/app/tmp/probe=written' ] ||
  fail "unexpected writable paths: $written"
mounts="$(k --namespace mqtt-lens get pod "$pod" --output \
  'jsonpath={range .spec.containers[*].volumeMounts[*]}{.mountPath}={.readOnly};{end}')"
[ "$mounts" = "/etc/mqtt-lens=true;/run/secrets/mqtt-lens=true;/app/tmp=;" ] ||
  fail "unexpected volume mounts: $mounts"
tmp_volume="$(k --namespace mqtt-lens get pod "$pod" --output \
  'jsonpath={.spec.volumes[?(@.emptyDir)].name}')"
[ "$tmp_volume" = tmp ] || fail "unexpected emptyDir volumes: $tmp_volume"
step "the root filesystem is read-only, only /app/tmp is writable"

# --- NetworkPolicy ------------------------------------------------------------------------

pod_ip="$(k --namespace mqtt-lens get pod "$pod" --output 'jsonpath={.status.podIP}')"
[ -n "$pod_ip" ] || fail "the app pod has no IP"
for host in "$pod_ip" mqtt-lens.mqtt-lens.svc.cluster.local; do
  expect open proxy probe "$host" 4000
  expect timeout monitoring probe "$host" 4000
  expect timeout other probe "$host" 4000
done
for host in "$pod_ip" mqtt-lens-metrics.mqtt-lens.svc.cluster.local; do
  expect open monitoring probe "$host" 9090
  expect timeout proxy probe "$host" 9090
  expect timeout other probe "$host" 9090
done

step "control: with an allow-all policy the other namespace connects"
k apply --filename "$files/allow-all.yaml"
expect open other probe "$pod_ip" 4000
expect open other probe "$pod_ip" 9090
k delete --filename "$files/allow-all.yaml"
expect timeout other probe "$pod_ip" 4000
expect timeout other probe "$pod_ip" 9090

# Egress: targets that are not in the values. The same targets answer a pod with no policy.
dashboard="$(k --namespace broker get pods --selector app=emqx --output 'jsonpath={.items[0].status.podIP}')"
proxy_ip="$(k --namespace proxy get pods --selector app=proxy --output 'jsonpath={.items[0].status.podIP}')"
[ -n "$dashboard" ] && [ -n "$proxy_ip" ] || fail "a target pod has no IP"
for target in "$dashboard 18083" "$proxy_ip 8443"; do
  read -r host port <<<"$target"
  expect open other probe "$host" "$port"
  expect timeout mqtt-lens "$pod" "$host" "$port"
done
expect open mqtt-lens "$pod" emqx.broker.svc.cluster.local 1883

# --- plain port-forward (the statement of the chart README) --------------------------------

forward mqtt-lens service/mqtt-lens 4000
location="$(curl -sS --max-time 20 -o /dev/null -w '%{redirect_url}' "http://localhost:$port/auth/login")"
[[ "$location" == *"redirect_uri=https%3A%2F%2Fmqtt-lens.example.com%2Fauth%2Fcallback"* ]] ||
  fail "unexpected login redirect through a plain port-forward"
step "a plain port-forward sends the login back to https://mqtt-lens.example.com"

# --- login and live topic -----------------------------------------------------------------

step "install Playwright and Chromium"
npm ci --ignore-scripts --prefix "$root/e2e"
"$root/e2e/node_modules/.bin/playwright" install chromium
forward proxy service/proxy 8443
proxy_port="$port"
forward idp service/keycloak 8080
idp_port="$port"

# browser MODE
browser() {
  local out
  out="$(PLAYWRIGHT="$root/e2e/node_modules/@playwright/test" PROXY_PORT="$proxy_port" \
    IDP_PORT="$idp_port" USER_PASSWORD="$(<"$secrets/user")" KUBECONFIG_FILE="$kubeconfig" \
    MODE="$1" node "$files/browser.js")" || {
    echo "$out"
    fail "the browser test ($1) failed"
  }
  echo "$out"
  grep -qx 'browser: pass' <<<"$out" || fail "the browser test ($1) gave no result"
}

browser live

# --- upgrade and rollback by digest -------------------------------------------------------

step "helm upgrade to the second digest"
h upgrade mqtt-lens "$chart" --namespace mqtt-lens --values "$files/values.yaml" \
  --set image.digest="$second"
wait_pod "$second"
if pod_runs "$first"; then fail "control: the image check accepts the wrong digest"; fi

step "helm rollback to revision 1"
h rollback mqtt-lens 1 --namespace mqtt-lens
wait_pod "$first"
if pod_runs "$second"; then fail "control: the image check accepts the wrong digest"; fi
retry 20 broker_has_app emqx || fail "after the rollback the app has no broker connection"
browser login

step "control: a digest that does not exist gives no ready pod"
absent="sha256:$(printf '0%.0s' {1..64})"
h upgrade mqtt-lens "$chart" --namespace mqtt-lens --values "$files/values.yaml" \
  --set image.digest="$absent"
waiting_for_image() {
  local out
  out="$(k --namespace mqtt-lens get pods --selector app.kubernetes.io/instance=mqtt-lens \
    --output 'jsonpath={.items[*].status.containerStatuses[0].state.waiting.reason}')" || return 1
  [[ "$out" == ErrImagePull || "$out" == ImagePullBackOff ]]
}
retry 40 waiting_for_image || fail "control: the pod of the absent digest does not wait for its image"
if retry 10 pod_runs "$absent"; then fail "control: a pod with an absent digest became ready"; fi
h rollback mqtt-lens 1 --namespace mqtt-lens
wait_pod "$first"

# --- anonymous broker ---------------------------------------------------------------------

step "anonymous broker, a Secret with no mqtt_password"
if broker_has_app emqx-anon; then fail "control: the anonymous broker has the app before the upgrade"; fi
h upgrade mqtt-lens "$chart" --namespace mqtt-lens --values "$files/values.yaml" \
  --values "$files/values-anonymous.yaml" --set image.digest="$first"
k --namespace mqtt-lens rollout status deployment/mqtt-lens --timeout=300s
wait_pod "$first"
retry 20 broker_has_app emqx-anon || fail "the app has no connection to the anonymous broker"
step "the app is connected to the anonymous broker"

step "control: anonymous = true with an mqtt_password key gives no ready pod"
h upgrade mqtt-lens "$chart" --namespace mqtt-lens --values "$files/values.yaml" \
  --values "$files/values-anonymous.yaml" --set image.digest="$first" \
  --set existingSecret=mqtt-lens-secrets
refused_password() {
  local out
  out="$(k --namespace mqtt-lens logs deployment/mqtt-lens --tail=200 2>&1)" || true
  [[ "$out" == *"mqtt_password must not exist"* ]]
}
retry 40 refused_password || fail "control: the app does not refuse the mqtt_password key"
if retry 10 pod_runs "$first"; then fail "control: the pod became ready with an mqtt_password key"; fi

step "all checks passed"
