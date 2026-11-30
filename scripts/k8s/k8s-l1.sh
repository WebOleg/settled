#!/usr/bin/env bash
# Starts the local L1 on the devnet's Kubernetes cluster (infra/k8s/l1): loads the
# genesis settings (infra/devnet/l1/values.env) as the ConfigMap l1-genesis-values,
# applies the manifests with their images promoted into the internal registry
# (scripts/lib/supply.sh), waits for the genesis Job and for geth, the beacon node and the
# validator client to be ready. Run again, it changes nothing that is in place. With
# --reset, deletes the L1 and its volumes first, for a new genesis.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
k8s_tools
fail() { echo "k8s-l1: $*"; exit 1; }
ns=settled-l1

if [ "${1:-}" = "--reset" ]; then
  "$K8S_BIN/kustomize" build infra/k8s/l1 | kc delete --ignore-not-found --wait=true -f - >/dev/null
  kc -n "$ns" delete pvc --all --wait=true >/dev/null
  kc -n "$ns" delete configmap l1-genesis-values --ignore-not-found >/dev/null
  echo "k8s-l1: removed the L1 and its volumes"
  exit 0
fi

kc -n "$ns" create configmap l1-genesis-values --from-file=values.env=infra/devnet/l1/values.env --dry-run=client -o yaml \
  | kc apply -f - >/dev/null
rendered="$(k8s_render infra/k8s/l1)" || fail "the L1's manifests, for the internal registry, do not hold to the rules"
k8s_apply "$rendered"
if ! kc -n "$ns" wait --for=condition=complete job/genesis --timeout=600s >/dev/null; then
  kc -n "$ns" logs job/genesis --all-containers --tail=40 || true
  echo "k8s-l1: the genesis Job did not complete"
  exit 1
fi
kc -n "$ns" logs job/genesis --all-containers | sed 's/^/k8s-l1: /'
for s in geth beacon validator; do
  if ! kc -n "$ns" rollout status "statefulset/$s" --timeout=600s >/dev/null; then
    kc -n "$ns" describe pod "$s-0" | tail -30
    kc -n "$ns" logs "$s-0" --all-containers --tail=30 || true
    echo "k8s-l1: $s is not ready"
    exit 1
  fi
done
echo "k8s-l1: ok, $(kc -n "$ns" get pods --no-headers | awk '{print $1 " " $3}' | tr '\n' ';' | sed 's/;$//; s/;/, /g')"
