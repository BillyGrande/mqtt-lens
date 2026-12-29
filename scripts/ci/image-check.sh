#!/usr/bin/env bash
# Check a built container image: not root (uid != 0), entrypoint is the release script,
# no native library (*.so) under /app, and a release (/app/lib) has the patched emqtt_frame
# module (patches/emqtt_frame.patch). The release of the app (/app/lib/mqtt_lens-*) does not
# start with publish.enabled = true. Fails closed: any problem exits 1.
# The *.so check of the build itself is scripts/ci/no-native-libs.sh.
# Usage: scripts/ci/image-check.sh <image>
set -euo pipefail

image="${1:-}"
[ -n "$image" ] || { echo "image-check: usage: image-check.sh <image>" >&2; exit 1; }
docker image inspect "$image" > /dev/null 2>&1 \
  || { echo "image-check: image $image not found" >&2; exit 1; }

fail=0

# User: empty, root, or uid 0 means root.
user="$(docker image inspect --format '{{.Config.User}}' "$image")"
uid="${user%%:*}"
case "$uid" in
  "" | 0 | root)
    echo "image-check: image runs as root (User='$user', uid 0)" >&2
    fail=1
    ;;
  *[!0-9]*)
    # A user name: resolve its uid inside the image.
    resolved="$(docker run --rm --pull=never --entrypoint id "$image" -u 2> /dev/null)" || resolved=""
    if [ -z "$resolved" ] || [ "$resolved" = "0" ]; then
      echo "image-check: user '$user' is root or has no uid" >&2
      fail=1
    fi
    ;;
esac

# Entrypoint: exec form, first word is the release script.
entrypoint="$(docker image inspect --format '{{json .Config.Entrypoint}}' "$image")"
case "$entrypoint" in
  '["/app/bin/mqtt_lens"'*) ;;
  *)
    echo "image-check: entrypoint is not /app/bin/mqtt_lens: $entrypoint" >&2
    fail=1
    ;;
esac

# Native libraries: search a copy of /app. No process runs in the image.
# The NIFs and drivers of the OTP apps crypto, asn1 and runtime_tools (and erts) are part of
# Erlang/OTP, not of a dependency, so they are allowed. Any other *.so fails.
cid="$(docker create --pull=never --entrypoint /app/bin/mqtt_lens "$image")"
tmp="$(mktemp -d)"
conf=""
run_name=""
cleanup() {
  docker rm -f "$cid" > /dev/null 2>&1 || true
  [ -z "$run_name" ] || docker rm -f "$run_name" > /dev/null 2>&1 || true
  rm -rf "$tmp" ${conf:+"$conf"}
}
trap cleanup EXIT
docker export "$cid" | tar -x -C "$tmp" --wildcards 'app/*' 2> /dev/null || true
found="$(find "$tmp" \( -name '*.so' -o -name '*.so.*' \) -print | sed "s|^$tmp||" \
  | grep -Ev '^/app/(lib/(crypto|asn1|runtime_tools)-[0-9.]+|erts-[0-9.]+)/' || true)"
if [ -n "$found" ]; then
  echo "image-check: .so files in /app:" >&2
  echo "$found" >&2
  fail=1
fi

# emqtt: the module of a release must have the patch (the function name stays after strip).
if [ -d "$tmp/app/lib" ]; then
  modules="$(find "$tmp/app/lib" -path '*/emqtt-*/ebin/emqtt_frame.beam' -print)"
  if [ -z "$modules" ]; then
    echo "image-check: no emqtt_frame module in /app/lib" >&2
    fail=1
  else
    while IFS= read -r module; do
      if ! grep -qa 'in_order_user_properties' "$module"; then
        echo "image-check: emqtt without patches/emqtt_frame.patch: ${module#"$tmp"}" >&2
        fail=1
      fi
    done <<< "$modules"
  fi
fi

# Sending (features/publish.md, P2.7): start the release with a complete config that has
# publish.enabled = true. It must stop, with the text of this stop: another reason shows
# nothing. The values are not secrets and there is no network.
if compgen -G "$tmp/app/lib/mqtt_lens-*" > /dev/null; then
  stop='publish.enabled = true is not available'
  conf="$(mktemp -d)"
  cat > "$conf/mqtt-lens.toml" << 'TOML'
public_host = "lens.example.org"
check_origin = ["https://lens.example.org"]

[oidc]
issuer = "https://id.example.org/realms/lens"
client_id = "mqtt-lens"
client_secret_file = "/run/secrets/mqtt-lens/oidc_client_secret"

[broker]
host = "broker.example.org"
anonymous = true

[publish]
enabled = true
anonymous = true
allowed_topics = ["image/check"]

[[roles]]
name = "image-check"
groups = ["/image-check"]
allow = ["image/#"]
publish = ["image/check"]
TOML
  for name in secret_key_base signing_salt encryption_salt oidc_client_secret; do
    printf 'image-check-%064d\n' 0 > "$conf/$name"
  done
  # The container user (65532) reads the files.
  chmod 755 "$conf"
  chmod 644 "$conf"/*

  run_name="image-check-publish-$$-$RANDOM"
  status=0
  out="$(timeout -k 5 60 docker run --name "$run_name" --pull=never --network none \
    -v "$conf/mqtt-lens.toml:/etc/mqtt-lens/mqtt-lens.toml:ro" \
    -v "$conf:/run/secrets/mqtt-lens:ro" \
    "$image" 2>&1)" || status=$?
  if [ "$status" -eq 0 ] || [ "$status" -eq 124 ] || [ "$status" -eq 137 ] \
    || ! grep -qF "$stop" <<< "$out"; then
    echo "image-check: the image does not stop for publish.enabled = true (status $status)" >&2
    head -c 2000 <<< "$out" >&2
    fail=1
  fi
fi

[ "$fail" -eq 0 ] || exit 1
echo "image-check: ok ($image)"
