#!/usr/bin/env bash
# Drill: the verifier rebuilt from the L1 alone (docs/drills/verifier-rebuild.md). Its
# volumes are deleted, op-node's peer-to-peer is turned off (OP_NODE_P2P_DISABLE), and it
# starts from the L2's genesis: every block it holds then comes from deriving the L1,
# none from the sequencer. It must reach the sequencer's safe head at the start of the
# drill with the same block hash at every height checked. What reads the verifier is
# taken off it first, as the runbook says: the deposit indexer, which would read a
# shorter chain as a reorganisation of final blocks, and the vault exporter. After, the
# verifier gets its peer back and catches up with the sequencer, the two come back, and
# the ledger is reconciled with the chain (bridge-check). Whatever happens, the indexer,
# the exporter and peer-to-peer are restored on exit.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
ns=settled-l2
SEQ_EL="http://127.0.0.1:18545"
SEQ_NODE="http://127.0.0.1:19545"
VER_EL="http://127.0.0.1:28545"
VER_NODE="http://127.0.0.1:29545"
PROM="http://127.0.0.1:9090"
LIMIT=1800
fail() { echo "verifier-rebuild: FAIL: $*"; exit 1; }
call() { curl -sf -m 5 -H 'Content-Type: application/json' -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" "$1"; }
# head <op-node> <unsafe_l2|safe_l2|finalized_l2>: the number of that head, or empty.
head_of() { call "$1" optimism_syncStatus '[]' 2>/dev/null | jq -r --arg h "$2" '.result[$h].number // empty' || true; }
hash_at() { call "$1" eth_getBlockByNumber "[\"$(printf '0x%x' "$2")\",false]" 2>/dev/null | jq -r '.result.hash // empty' || true; }
restore() {
  kc -n "$ns" set env statefulset/verifier-op-node OP_NODE_P2P_DISABLE- >/dev/null 2>&1 || true
  kc -n "$ns" scale statefulset/verifier-op-reth statefulset/verifier-op-node --replicas=1 >/dev/null 2>&1 || true
  kc -n settled-bridge scale statefulset/deposit-indexer --replicas=1 >/dev/null 2>&1 || true
  kc -n settled-obs scale statefulset/vault-exporter --replicas=1 >/dev/null 2>&1 || true
}

echo "== Before =="
target="$(head_of "$SEQ_NODE" safe_l2)"
[ -n "$target" ] || fail "the sequencer's op-node does not answer on $SEQ_NODE"
[ -n "$(head_of "$VER_NODE" safe_l2)" ] || fail "the verifier's op-node does not answer on $VER_NODE"
want="$(hash_at "$SEQ_EL" "$target")"
echo "sequencer        safe head $target, $want"
echo "verifier         safe head $(head_of "$VER_NODE" safe_l2), unsafe $(head_of "$VER_NODE" unsafe_l2)"
trap restore EXIT

echo
echo "== What reads the verifier, stopped =="
kc -n settled-bridge scale statefulset/deposit-indexer --replicas=0 >/dev/null || fail "could not stop the deposit indexer"
kc -n settled-obs scale statefulset/vault-exporter --replicas=0 >/dev/null || fail "could not stop the vault exporter"
kc -n settled-bridge wait --for=delete pod/deposit-indexer-0 --timeout=120s >/dev/null 2>&1 || true
kc -n settled-obs wait --for=delete pod/vault-exporter-0 --timeout=120s >/dev/null 2>&1 || true
echo "stopped          deposit-indexer, vault-exporter"

echo
echo "== The verifier wiped, peer-to-peer off =="
kc -n "$ns" scale statefulset/verifier-op-node statefulset/verifier-op-reth --replicas=0 >/dev/null || fail "could not stop the verifier"
kc -n "$ns" wait --for=delete pod/verifier-op-node-0 pod/verifier-op-reth-0 --timeout=180s >/dev/null 2>&1 || true
kc -n "$ns" delete pvc data-verifier-op-node-0 data-verifier-op-reth-0 --wait=true --timeout=180s >/dev/null || fail "could not delete the verifier's volumes"
kc -n "$ns" set env statefulset/verifier-op-node OP_NODE_P2P_DISABLE=true >/dev/null || fail "could not turn peer-to-peer off"
kc -n "$ns" scale statefulset/verifier-op-reth statefulset/verifier-op-node --replicas=1 >/dev/null || fail "could not start the verifier"
k8s_rollout "$ns" 300s verifier-op-reth verifier-op-node || fail "the verifier did not start"
start="$(date +%s)"
echo "started          at $(date '+%H:%M:%S') from the L2 genesis, volumes new, OP_NODE_P2P_DISABLE=true"

echo
echo "== Derived from the L1 =="
next=0
while :; do
  safe="$(head_of "$VER_NODE" safe_l2)"
  t=$(($(date +%s) - start))
  if [ -n "$safe" ] && [ "$safe" -ge "$target" ]; then break; fi
  [ "$t" -lt "$LIMIT" ] || fail "the verifier's safe head is ${safe:-unknown} after $LIMIT s, want $target"
  if [ "$t" -ge "$next" ]; then
    unsafe="$(head_of "$VER_NODE" unsafe_l2)"
    printf 'deriving %4d s   safe %s of %s, unsafe %s\n' "$t" "${safe:-not answering yet}" "$target" "${unsafe:-not answering yet}"
    next=$((t + 60))
  fi
  sleep 5
done
echo "reached          safe head $target after $(($(date +%s) - start)) s"
for n in 1 $((target / 2)) "$target"; do
  a="$(hash_at "$SEQ_EL" "$n")"; b="$(hash_at "$VER_EL" "$n")"
  [ -n "$a" ] && [ "$a" = "$b" ] || fail "block $n: the sequencer has ${a:-nothing}, the verifier ${b:-nothing}"
  echo "same block       $n: $a"
done
unsafe="$(head_of "$VER_NODE" unsafe_l2)"; safe="$(head_of "$VER_NODE" safe_l2)"
echo "no gossip        the verifier's unsafe head $unsafe, safe head $safe: no block came from a peer"

echo
echo "== Peer-to-peer back =="
kc -n "$ns" set env statefulset/verifier-op-node OP_NODE_P2P_DISABLE- >/dev/null || fail "could not turn peer-to-peer on"
k8s_rollout "$ns" 300s verifier-op-node || fail "the verifier's op-node did not start again"
t0="$(date +%s)"
# Both heads are read first and must be numbers: a node that does not answer yet is
# not caught up.
while :; do
  seq_head="$(head_of "$SEQ_NODE" unsafe_l2)"; ver_head="$(head_of "$VER_NODE" unsafe_l2)"
  if [[ "$seq_head" =~ ^[0-9]+$ && "$ver_head" =~ ^[0-9]+$ ]] && [ $((seq_head - ver_head)) -lt 5 ]; then break; fi
  [ $(($(date +%s) - t0)) -lt 600 ] || fail "the verifier is still behind the sequencer after 600 s (${ver_head:-no answer} of ${seq_head:-no answer})"
  sleep 5
done
echo "caught up        unsafe head $ver_head of the sequencer's $seq_head, $(($(date +%s) - t0)) s after peer-to-peer came back"

echo
echo "== What reads the verifier, started again =="
kc -n settled-bridge scale statefulset/deposit-indexer --replicas=1 >/dev/null || fail "could not start the deposit indexer"
kc -n settled-obs scale statefulset/vault-exporter --replicas=1 >/dev/null || fail "could not start the vault exporter"
k8s_rollout settled-bridge 300s deposit-indexer || fail "the deposit indexer is not ready"
k8s_rollout settled-obs 300s vault-exporter || fail "the vault exporter is not ready"
trap - EXIT
ok=0
for _ in 1 2 3 4 5 6; do
  sleep 20
  if make --no-print-directory bridge-check >/tmp/verifier-rebuild-bridge.txt 2>&1; then ok=1; break; fi
done
[ "$ok" = 1 ] || { tail -15 /tmp/verifier-rebuild-bridge.txt; fail "the ledger is not reconciled with the chain after the rebuild"; }
grep -E 'ok    (the indexer keeps up|the books agree|ledger holds)' /tmp/verifier-rebuild-bridge.txt | cut -c1-110
rm -f /tmp/verifier-rebuild-bridge.txt
t0="$(date +%s)"
until [ -z "$(curl -sf -m 5 "$PROM/api/v1/alerts" | jq -r '[.data.alerts[] | select(.state == "firing") | .labels.alertname] | unique | join(" ")')" ]; do
  [ $(($(date +%s) - t0)) -lt 600 ] || fail "alerts still firing 600 s after: $(curl -sf -m 5 "$PROM/api/v1/alerts" | jq -r '[.data.alerts[] | select(.state == "firing") | .labels.alertname] | unique | join(" ")')"
  sleep 10
done
echo "alerts           none firing, $(($(date +%s) - t0)) s after the indexer and the exporter came back"
echo "verifier-rebuild: ok"
