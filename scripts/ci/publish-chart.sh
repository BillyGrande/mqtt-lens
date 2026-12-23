#!/usr/bin/env bash
# Package the Helm chart for one version and push it to GHCR.
# It changes only a copy of deploy/helm/mqtt-lens: version, appVersion and image.digest.
# Then: helm lint, helm package, helm push. helm push needs a login to ghcr.io.
# Usage: scripts/ci/publish-chart.sh [--dry-run] [--out DIR] VERSION IMAGE_DIGEST
#   VERSION       X.Y.Z or X.Y.Z-<pre-release>, with no "v"
#   IMAGE_DIGEST  sha256:<64 lower-case hex characters>
#   --out DIR     keep the package in DIR
#   --dry-run     do all steps but the push
# After a push, the chart digest goes to $GITHUB_OUTPUT as "digest=sha256:...".
set -euo pipefail
export LC_ALL=C

registry="oci://ghcr.io/billygrande/charts"

die() {
  echo "publish-chart: $*" >&2
  exit 1
}

usage() {
  die "usage: publish-chart.sh [--dry-run] [--out DIR] VERSION IMAGE_DIGEST"
}

dry_run=0
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)
      dry_run=1
      shift
      ;;
    --out)
      [ $# -ge 2 ] && [ -n "$2" ] || usage
      out="$2"
      shift 2
      ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ $# -eq 2 ] || usage
version="$1"
image_digest="$2"

# Semver 2.0 with no build metadata. "^" and "$" are the ends of the whole text.
number='(0|[1-9][0-9]*)'
part='(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
semver="^$number\\.$number\\.$number(-$part(\\.$part)*)?\$"
[[ "$version" =~ $semver ]] || die "not a version: $version"
[[ "$image_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "not an image digest: $image_digest"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chart="$work/mqtt-lens"
cp -R "$root/deploy/helm/mqtt-lens" "$chart"

# Set the two top-level keys of Chart.yaml. Each key must be there one time.
awk -v version="$version" '
  /^version:/ { print "version: \"" version "\""; v++; next }
  /^appVersion:/ { print "appVersion: \"" version "\""; a++; next }
  { print }
  END { if (v != 1 || a != 1) exit 1 }
' "$chart/Chart.yaml" > "$work/Chart.yaml" \
  || die "Chart.yaml must have version and appVersion, each one time"

# Set image.digest: the key "digest" that is a direct child of the top-level key "image".
awk -v digest="$image_digest" '
  /^[^ \t#]/ { in_image = ($0 ~ /^image:[ \t]*(#.*)?$/); indent = 0 }
  in_image && /^[ \t]+[^ \t#]/ {
    match($0, /^[ \t]+/)
    if (indent == 0) indent = RLENGTH
    if (RLENGTH == indent && substr($0, indent + 1) ~ /^digest:/) {
      print substr($0, 1, indent) "digest: \"" digest "\""
      n++
      next
    }
  }
  { print }
  END { if (n != 1) exit 1 }
' "$chart/values.yaml" > "$work/values.yaml" \
  || die "values.yaml must have image.digest one time"

cp "$work/Chart.yaml" "$chart/Chart.yaml"
cp "$work/values.yaml" "$chart/values.yaml"

# The example values are only for lint. They are not part of the published chart.
examples="$chart/ci/default-values.yaml"
if [ -f "$examples" ]; then
  helm lint "$chart" --values "$examples"
  rm "$examples"
else
  helm lint "$chart"
fi

helm package "$chart" --destination "$work/package"
package="$work/package/mqtt-lens-$version.tgz"
[ -f "$package" ] || die "helm did not make mqtt-lens-$version.tgz"

if [ -n "$out" ]; then
  mkdir -p "$out"
  cp "$package" "$out/"
fi

if [ "$dry_run" -eq 1 ]; then
  echo "publish-chart: dry run, nothing pushed"
  exit 0
fi

# helm 3 writes the digest to stderr.
if ! result="$(helm push "$package" "$registry" 2>&1)"; then
  printf '%s\n' "$result" >&2
  die "helm push failed"
fi
printf '%s\n' "$result"
digest="$(printf '%s\n' "$result" | sed -n 's/^Digest: *\(sha256:[0-9a-f]\{64\}\) *$/\1/p')"
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "helm push gave no digest"
echo "digest=$digest" >> "${GITHUB_OUTPUT:-/dev/null}"
