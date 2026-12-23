#!/usr/bin/env bash
# Browser test (Playwright, Chromium) against the app, Keycloak and EMQX. Used by
# `make e2e` and CI. Rules: specs/architecture/supply-chain.md, "Browser test
# dependencies".
#
#   e2e.sh                     check the rules, then run the test
#   e2e.sh --check-rules DIR   only check the rules on DIR (needs jq only)
set -euo pipefail

exact='^[0-9]+[.][0-9]+[.][0-9]+(-[0-9A-Za-z.-]+)?$'

fail() {
  echo "e2e rules: $1" >&2
  exit 1
}

check_rules() {
  local dir="$1" file problems
  for file in package.json package-lock.json playwright.config.ts; do
    [ -f "$dir/$file" ] || fail "$file is missing"
  done
  for file in package.json package-lock.json; do
    jq -e 'type == "object"' "$dir/$file" >/dev/null 2>&1 || fail "$file is not a JSON object"
  done

  # One line for each broken rule. A jq error also stops the script (fail closed).
  problems="$(jq -r -n --arg exact "$exact" \
    --slurpfile package "$dir/package.json" \
    --slurpfile lock "$dir/package-lock.json" '
      def specs: [.dependencies, .devDependencies, .optionalDependencies] | map(. // {}) | add;
      ($package[0] | specs) as $specs
      | $lock[0].packages as $packages
      | if ($packages | type) != "object" then "package-lock.json has no packages map"
        else
          (if $specs | has("@playwright/test") then empty
           else "package.json has no @playwright/test" end),
          ($specs | to_entries[]
           | .key as $name | .value as $spec
           | if ($spec | type) != "string" or ($spec | test($exact) | not)
             then "package.json: \($name) has no exact version"
             elif ($packages[""] | specs)[$name] != $spec
                  or $packages["node_modules/\($name)"].version != $spec
             then "package-lock.json: \($name) does not have the version of package.json"
             else empty end),
          ($packages | to_entries[]
           | select(.key != "")
           | select((.value.integrity | type) != "string" or .value.integrity == "")
           | "package-lock.json: \(.key) has no integrity hash")
        end')"
  [ -z "$problems" ] || fail "$problems"

  if grep -Eiq 'firefox|webkit' "$dir/playwright.config.ts"; then
    fail "playwright.config.ts names a browser that is not Chromium"
  fi
}

if [ "${1:-}" = "--check-rules" ]; then
  check_rules "${2:?usage: e2e.sh --check-rules DIR}"
  exit 0
fi

cd "$(git rev-parse --show-toplevel)"
check_rules e2e

COMPOSE=(docker compose -f deploy/docker-compose.yml)

cleanup() {
  rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "e2e: failed (exit $rc), container logs follow" >&2
    "${COMPOSE[@]}" logs --no-color --tail=80 >&2 || true
  fi
  "${COMPOSE[@]}" down -v --remove-orphans >&2 || true
  exit "$rc"
}
trap cleanup EXIT

echo "e2e: starting EMQX and Keycloak (waiting for both health checks)"
"${COMPOSE[@]}" up -d --wait --wait-timeout 300

echo "e2e: building the app and its assets"
export MIX_ENV=test
mix deps.get
mix assets.setup
scripts/ci/tool-sums.sh
mix assets.build

echo "e2e: installing Playwright and Chromium"
npm ci --ignore-scripts --prefix e2e
e2e/node_modules/.bin/playwright install chromium

echo "e2e: browser test"
e2e/node_modules/.bin/playwright test --config e2e/playwright.config.ts

echo "e2e: all checks passed"
