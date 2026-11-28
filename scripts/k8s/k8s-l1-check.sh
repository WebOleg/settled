#!/usr/bin/env bash
# Shows that the L1 on Kubernetes is the devnet's L1: l1-check passes against it, it
# finalizes, a blob transaction is included, every pod runs unprivileged as the
# restricted standard asks, and after every pod is deleted the chain goes on from its
# volumes, its genesis kept. Its ports on this machine are the compose devnet's plus
# 30000 while the devnet moves onto Kubernetes (infra/k8s/kind.yaml).
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
ns=settled-l1
export L1_EL="http://127.0.0.1:38545" L1_CL="http://127.0.0.1:34000"
fail() { echo "k8s-l1-check: FAIL: $*"; exit 1; }
rpc() {
  curl -sf -m 3 -H 'Content-Type: application/json' -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}" "$L1_EL" | jq -r '.result'
}
block() { printf '%d' "$(rpc eth_blockNumber '[]')"; }

echo "== l1-check against the cluster's L1 =="
scripts/devnet/l1-check.sh

echo
echo "== The pods =="
kc -n "$ns" get pods -o json | jq -r '.items[] | [.metadata.name, .status.phase,
  (.spec.securityContext.runAsUser | tostring), (.spec.securityContext.runAsNonRoot | tostring),
  ([.spec.containers[].securityContext.readOnlyRootFilesystem] | all | tostring),
  ([.spec.containers[].securityContext.capabilities.drop[]] | unique | join(","))] | @tsv' \
  | awk -F'\t' '{printf "pod              %-22s %-9s uid %s, non-root %s, read-only root %s, drops %s\n", $1, $2, $3, $4, $5, $6}'
bad="$(kc -n "$ns" get pods -o json | jq -r '[.items[] | select(.spec.securityContext.runAsNonRoot != true or
  ([.spec.containers[].securityContext.readOnlyRootFilesystem] | all | not))] | length')"
[ "$bad" = 0 ] || fail "$bad pods run as root or write their root file system"

echo
echo "== A pod in another namespace, its own way out open, cannot reach geth =="
# The probe runs geth's image, the reference the StatefulSet pins, unprivileged, in the
# L2's namespace, with a policy that lets it out to any address on 8545: if it does not
# get through, geth's side refused it.
probe_ref="$(kc -n "$ns" get statefulset geth -o jsonpath='{.spec.template.spec.containers[0].image}')"
probe_cleanup() { kc -n settled-l2 delete pod,networkpolicy -l settled/probe=k8s-l1-check --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap probe_cleanup EXIT
kc -n settled-l2 apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: k8s-l1-probe, labels: {settled/probe: k8s-l1-check}}
spec:
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $probe_ref
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: k8s-l1-probe-out, labels: {settled/probe: k8s-l1-check}}
spec:
  podSelector: {matchLabels: {settled/probe: k8s-l1-check}}
  policyTypes: [Egress]
  egress: [{ports: [{protocol: TCP, port: 8545}]}]
YAML
kc -n settled-l2 wait --for=condition=Ready pod/k8s-l1-probe --timeout=120s >/dev/null || fail "the probe in settled-l2 is not ready"
target="http://geth.$ns.svc.cluster.local:8545"
if kc -n settled-l2 exec k8s-l1-probe -- wget -q -T 4 -O- --header 'Content-Type: application/json' \
  --post-data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "$target" >/dev/null 2>&1; then
  fail "a pod in settled-l2 reached geth's JSON-RPC"
fi
kc -n settled-l2 exec k8s-l1-probe -- nslookup "geth.$ns.svc.cluster.local" >/dev/null 2>&1 || fail "the probe cannot resolve geth: the test would prove nothing"
echo "isolation        a pod in settled-l2, out on 8545 by its own policy, resolves geth and is refused at $target"
probe_cleanup

echo
echo "== Finality =="
t=0
until fin="$(curl -sf -m 3 "$L1_CL/eth/v1/beacon/states/head/finality_checkpoints" | jq -r '.data.finalized.epoch')" && [ "${fin:-0}" -ge 1 ]; do
  [ "$t" -lt 1500 ] || fail "nothing finalized after 25 min"
  sleep 15; t=$((t + 15))
done
echo "finality         epoch $fin finalized, after $t s of waiting; finalized block $(printf '%d' "$(rpc eth_getBlockByNumber '["finalized", false]' | jq -r '.number')")"

echo
echo "== A blob transaction =="
mnemonic="$(scripts/devnet/mnemonic.sh)"
SETTLED_DEVNET_MNEMONIC="$mnemonic" go run ./cmd/l1-blob-check -rpc "$L1_EL" | tail -3
unset mnemonic

echo
echo "== Every pod deleted: the chain goes on from its volumes =="
before="$(block)"
uid="$(kc -n "$ns" get job genesis -o jsonpath='{.metadata.uid}')"
kc -n "$ns" delete pod geth-0 beacon-0 validator-0 --wait=true >/dev/null
for s in geth beacon validator; do
  kc -n "$ns" rollout status "statefulset/$s" --timeout=300s >/dev/null || fail "$s did not come back"
done
t=0
until now="$(block 2>/dev/null)" && [ "$now" -gt "$before" ]; do
  [ "$t" -lt 300 ] || fail "no block after $before since the restart"
  sleep 5; t=$((t + 5))
done
[ "$(kc -n "$ns" get job genesis -o jsonpath='{.metadata.uid}')" = "$uid" ] || fail "the genesis Job was made again"
echo "restart          head $before before, $now after; the genesis kept"
scripts/devnet/l1-check.sh | tail -2
echo "k8s-l1-check: ok"
