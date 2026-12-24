#!/usr/bin/env bash
# Apply patches/emqtt_frame.patch to the Hex source of emqtt (deps/emqtt), and remove each
# _build/<env>/lib/emqtt with the module from before the patch, so that mix compiles emqtt
# again. A second run changes nothing. Fails closed: any problem exits 1.
# `mix deps.get` runs this script (alias in mix.exs).
# Usage: scripts/ci/patch-deps.sh [ROOT]
set -euo pipefail

patch_name="patches/emqtt_frame.patch"
# A function that only the patched module has. image-check.sh looks for the same name.
marker="in_order_user_properties"

die() {
  echo "patch-deps: $patch_name: $*" >&2
  exit 1
}

root="${1:-$(dirname "${BASH_SOURCE[0]}")/../..}"
root="$(cd "$root" && pwd -P)" || die "no folder $root"
[ -f "$root/mix.lock" ] || die "$root is not a project folder (no mix.lock)"

patch_file="$root/$patch_name"
dep="$root/deps/emqtt"
source_file="$dep/src/emqtt_frame.erl"

command -v patch > /dev/null || die "the command 'patch' is not installed"
# An empty file is a valid input for patch, so look at the content.
grep -q "^+.*$marker" "$patch_file" || die "the patch file is missing, empty or wrong"
[ -f "$source_file" ] || die "no source $source_file (run mix deps.get)"

run_patch() {
  patch -p1 --force --fuzz=0 --no-backup-if-mismatch -d "$dep" -i "$patch_file" "$@"
}

# The reverse applies: the source has the patch already.
if ! run_patch --reverse --dry-run > /dev/null 2>&1; then
  run_patch --dry-run > /dev/null \
    || die "it does not apply to $source_file (a different emqtt version?)"
  run_patch > /dev/null || die "patch failed on $source_file"
  echo "patch-deps: applied $patch_name"
fi

# Look at the content of the module, not at file times.
for build in "$root"/_build/*/lib/emqtt; do
  module="$build/ebin/emqtt_frame.beam"
  if [ -f "$module" ] && ! grep -qa "$marker" "$module"; then
    rm -rf "$build"
    echo "patch-deps: removed $build (module from before $patch_name)"
  fi
done
