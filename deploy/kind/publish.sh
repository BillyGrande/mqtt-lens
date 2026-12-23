#!/usr/bin/env bash
# Publish one message to EMQX from the publisher pod. Used by browser.js.
#   publish.sh KUBECONFIG TOPIC PAYLOAD
set -euo pipefail

# The password stays in the environment of the pod.
kubectl --kubeconfig "$1" --namespace broker exec publisher -- \
  sh -c 'mosquitto_pub -h emqx -u test-publisher -P "$PUBLISHER_PASSWORD" -q 1 -t "$1" -m "$2"' \
  sh "$2" "$3"
