#!/usr/bin/env bash
# Shows that the L2 on Kubernetes is the devnet's L2: l2-check passes against it (the
# sequencer builds blocks, the batcher's blobs reach the cluster's L1, the verifier is
# connected by the expected peer IDs, derives the same chain and state), every pod runs
# unprivileged as the restricted standard asks, and a pod in another namespace, let out
# by its own policy, cannot reach op-reth. Its ports on this machine are the compose
# devnet's plus 30000 (infra/k8s/kind.yaml).
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
ns=settled-l2
fail() { echo "k8s-l2-check: FAIL: $*"; exit 1; }
tmp="$(mktemp -d)"
probe_cleanup() { kc -n settled-bridge delete pod,networkpolicy -l settled/probe=k8s-l2-check --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap 'probe_cleanup; rm -rf "$tmp"' EXIT

echo "== l2-check against the cluster's L2 =="
kc -n "$ns" get configmap l2-deployment -o jsonpath='{.data.rollup\.json}' >"$tmp/rollup.json"
jq -e '.batch_inbox_address' "$tmp/rollup.json" >/dev/null || fail "no rollup.json in the ConfigMap l2-deployment; make k8s-l2-up"
L2_SEQ_PEER="$(kc -n "$ns" get configmap l2-peers -o jsonpath='{.data.sequencer-peer}')"
L2_VER_PEER="$(kc -n "$ns" get configmap l2-peers -o jsonpath='{.data.verifier-peer}')"
export L2_SEQ_PEER L2_VER_PEER L2_ROLLUP="$tmp/rollup.json" L1_EL="http://127.0.0.1:38545" \
  L2_EL="http://127.0.0.1:48545" L2_NODE="http://127.0.0.1:49545" \
  L2_VER_EL="http://127.0.0.1:58545" L2_VER_NODE="http://127.0.0.1:59545"
scripts/devnet/l2-check.sh

echo
echo "== The pods =="
pods="$(kc -n "$ns" get pods -o json)"
jq -r '.items[] | select(.status.phase != "Succeeded") | [.metadata.name, .status.phase,
  (.spec.securityContext.runAsUser | tostring), (.spec.securityContext.runAsNonRoot | tostring),
  ([.spec.containers[].securityContext.readOnlyRootFilesystem] | all | tostring),
  ([.spec.containers[].securityContext.capabilities.drop[]] | unique | join(","))] | @tsv' <<<"$pods" \
  | awk -F'\t' '{printf "pod              %-22s %-9s uid %s, non-root %s, read-only root %s, drops %s\n", $1, $2, $3, $4, $5, $6}'
bad="$(jq -r '[.items[] | select(.spec.securityContext.runAsNonRoot != true or
  ([.spec.containers[].securityContext.readOnlyRootFilesystem] | all | not))] | length' <<<"$pods")"
[ "$bad" = 0 ] || fail "$bad pods run as root or write their root file system"

echo
echo "== A pod in another namespace, its own way out open, cannot reach op-reth =="
probe_ref="$(kc -n settled-l1 get statefulset geth -o jsonpath='{.spec.template.spec.containers[0].image}')"
kc -n settled-bridge apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: k8s-l2-probe, labels: {settled/probe: k8s-l2-check}}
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
metadata: {name: k8s-l2-probe-out, labels: {settled/probe: k8s-l2-check}}
spec:
  podSelector: {matchLabels: {settled/probe: k8s-l2-check}}
  policyTypes: [Egress]
  egress: [{ports: [{protocol: TCP, port: 8545}]}]
YAML
kc -n settled-bridge wait --for=condition=Ready pod/k8s-l2-probe --timeout=120s >/dev/null || fail "the probe in settled-bridge is not ready"
target="http://op-reth.$ns.svc.cluster.local:8545"
if kc -n settled-bridge exec k8s-l2-probe -- wget -q -T 4 -O- --header 'Content-Type: application/json' \
  --post-data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "$target" >/dev/null 2>&1; then
  fail "a pod in settled-bridge reached $target"
fi
kc -n settled-bridge exec k8s-l2-probe -- nslookup "op-reth.$ns.svc.cluster.local" >/dev/null 2>&1 || fail "the probe cannot resolve op-reth: the test would prove nothing"
echo "isolation        a pod in settled-bridge, out on 8545 by its own policy, resolves op-reth and is refused at $target"
echo "k8s-l2-check: ok"
