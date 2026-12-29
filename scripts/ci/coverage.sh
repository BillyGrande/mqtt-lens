#!/usr/bin/env bash
# Coverage gate for the security modules (ml-1qx.2, ml-afc.10, ml-dek.9, ml-orl.7).
# Usage: scripts/ci/coverage.sh [REPORT]
#   With REPORT: read the `mix test --cover` summary from the file REPORT.
#   Without REPORT: run `mix test --cover` and read its output. Fail when mix fails.
# Pass only when each listed module has exactly 100.00% in the percentage column.
# Fail closed: a module that is missing from the report fails.
set -euo pipefail

modules=(
  MqttLens.Authz MqttLens.Authz.Scope MqttLens.Authz.Role MqttLens.Authz.Topic MqttLens.Display
  MqttLens.Auth.Sessions MqttLens.Auth.Flows MqttLens.Auth.Oidc MqttLens.Config.Oidc
  MqttLensWeb.Auth MqttLensWeb.AuthController
  MqttLensWeb.LiveEvents MqttLensWeb.TopicTree MqttLensWeb.LiveLimits
  MqttLensWeb.TopicTreeCache
  MqttLens.Authz.PublishScope MqttLens.Audit MqttLens.Publish MqttLens.Publish.Limits
  MqttLens.Publisher MqttLens.Publisher.Client MqttLens.Publisher.Client.Emqtt
  MqttLens.Broker.Connection
)

if [ "$#" -gt 1 ]; then
  echo "usage: coverage.sh [REPORT]" >&2
  exit 2
fi

if [ "$#" -eq 1 ]; then
  report=$(cat -- "$1")
else
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  status=0
  mix test --cover >"$tmp" 2>&1 || status=$?
  cat "$tmp"
  if [ "$status" -ne 0 ]; then
    echo "coverage.sh: mix test --cover failed (exit $status)" >&2
    exit 1
  fi
  report=$(cat "$tmp")
fi

fail=0
for module in "${modules[@]}"; do
  if printf '%s\n' "$report" | awk -F'|' -v m="$module" '
    NF == 4 {
      pct = $2; name = $3
      gsub(/^[ \t]+|[ \t]+$/, "", pct)
      gsub(/^[ \t]+|[ \t]+$/, "", name)
      if (name == m && pct == "100.00%") found = 1
    }
    END { exit found ? 0 : 1 }'; then
    :
  else
    echo "coverage.sh: $module is not at 100.00% or is missing from the report" >&2
    fail=1
  fi
done

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "coverage.sh: all gated modules at 100.00%"
