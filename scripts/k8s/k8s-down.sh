#!/usr/bin/env bash
# Deletes the devnet's local Kubernetes cluster, and everything in it; the image caches,
# outside it, are kept. With --stop, only stops its node, which keeps every volume.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
k8s_tools
if [ "${1:-}" = "--stop" ]; then
  # Stopped, the node keeps every volume; make up starts it again (k8s-up.sh).
  docker stop "$K8S_CLUSTER-control-plane" >/dev/null 2>&1 && echo "k8s-down: the node is stopped, its data kept" \
    || echo "k8s-down: the node is not running"
  exit 0
fi
"$K8S_BIN/kind" delete cluster --name "$K8S_CLUSTER"
