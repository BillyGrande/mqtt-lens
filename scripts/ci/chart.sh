#!/usr/bin/env bash
# Check the Helm chart: helm lint, helm template and kubeconform for each example in
# deploy/helm/mqtt-lens/ci/. Used by `make chart` and CI. It needs no cluster.
# kubeconform is downloaded at a fixed version and checked against its SHA-256. The
# schemas come from fixed commits.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
export KUBECONFIG=/dev/null

chart=deploy/helm/mqtt-lens

kubeconform_version=v0.7.0
kubernetes_version=1.33.0
# https://github.com/yannh/kubernetes-json-schema
core_schemas_commit=d1c4696e4196b30341bd6831f1eaead0585ce936
# https://github.com/datreeio/CRDs-catalog (HTTPRoute)
crd_schemas_commit=949aa8790a8382b195262b7b0655f7c91989fb62

fail() {
  echo "chart: $*" >&2
  exit 1
}

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64 | Linux/amd64)
    platform=linux-amd64
    sum=c31518ddd122663b3f3aa874cfe8178cb0988de944f29c74a0b9260920d115d3
    ;;
  Linux/aarch64 | Linux/arm64)
    platform=linux-arm64
    sum=cc907ccf9e3c34523f0f32b69745265e0a6908ca85b92f41931d4537860eb83c
    ;;
  *) fail "unsupported platform $(uname -s)/$(uname -m)" ;;
esac

command -v helm >/dev/null || fail "helm is not installed"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

curl -fsSL --proto '=https' --retry 3 --max-time 120 -o "$tmp/kubeconform.tar.gz" \
  "https://github.com/yannh/kubeconform/releases/download/$kubeconform_version/kubeconform-$platform.tar.gz"
echo "$sum  $tmp/kubeconform.tar.gz" | sha256sum --check --status \
  || fail "the SHA-256 of the kubeconform download is wrong"
tar -xzf "$tmp/kubeconform.tar.gz" -C "$tmp" kubeconform

core="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$core_schemas_commit"
core+='/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json'
crds="https://raw.githubusercontent.com/datreeio/CRDs-catalog/$crd_schemas_commit"
crds+='/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

for example in default httproute ingress; do
  values="$chart/ci/$example-values.yaml"
  echo "chart: $example"
  helm lint "$chart" --strict --values "$values"
  helm template mqtt-lens "$chart" --namespace mqtt-lens --values "$values" >"$tmp/$example.yaml"
  "$tmp/kubeconform" -strict -summary -kubernetes-version "$kubernetes_version" \
    -schema-location "$core" -schema-location "$crds" "$tmp/$example.yaml"
done

echo "chart: ok"
