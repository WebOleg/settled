#!/usr/bin/env bash
# The devnet end to end, as CI runs it on every push to main (.github/workflows/e2e.yml)
# and anyone can here: make up from nothing on a new cluster, then each part shown to
# work and to hold to its rules: the cluster's admission of signed images only, Pod
# Security and network policies, isolation and unprivileged pods on the L1 and the L2,
# the ledger reconciled with the chain to the wei, a deposit credited once final, a
# withdrawal paid by the payer through the signer and kms-dev and settled once final,
# the two alert drills (an alert firing and clearing for a stopped batcher and a stopped
# PostgreSQL), and the incident drills (docs/drills): an L2 transaction forced in
# through the L1, a wrong proposal blacklisted by the guardian, the verifier rebuilt
# from the L1 with peer-to-peer off; the L2 started on the previous node release and
# upgraded to the current one while it runs; and the Karst hard fork, scheduled after
# genesis, shown activated (docs/upgrades); and kona-client, the program the CANNON_KONA
# dispute game proves, built for the L2 with its absolute prestate (docs/faultproofs),
# after the checks, on a runner the cluster no longer needs for them, and the
# permissionless kona game on it: a wrong root defeated by op-challenger, and a true root
# disputed down to the VM's step. The ledger can be reconciled only once the vault's
# deployment is final, which takes two L1 epochs after it is batched: that is waited
# for. With --diagnose, prints what a failed run leaves to look at: every pod and the
# last lines of each one not ready. With --part chain or --part faultproofs, runs one
# half on its own devnet, as CI runs both at once: the chain (everything above but kona)
# or the fault proofs (make up on the current release, kona's prestates, the kona game
# with a wrong root, and a true root disputed down to the VM's step).
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh

part=all
if [ "${1:-}" = "--part" ]; then
  case "${2:-}" in chain|faultproofs) part="$2" ;; *) echo "e2e: --part is chain or faultproofs"; exit 1 ;; esac
fi
if [ "${1:-}" = "--diagnose" ]; then
  kc get pods -A -o wide || true
  for p in $(kc get pods -A --no-headers 2>/dev/null | awk '$4 != "Running" && $4 != "Completed" {print $1 "/" $2}'); do
    echo "== $p"
    kc -n "${p%%/*}" describe pod "${p#*/}" | tail -20 || true
    kc -n "${p%%/*}" logs "${p#*/}" --all-containers --tail=40 || true
  done
  exit 0
fi

step() {
  local t
  t=$(date +%s)
  echo "== e2e: make $1"
  make --no-print-directory "$1"
  echo "== e2e: make $1 ok in $(( $(date +%s) - t )) s"
}

started=$(date +%s)
if [ "$part" = faultproofs ]; then
  for target in up kona-prestate drill-kona-game drill-kona-step status; do step "$target"; done
  echo "e2e: ok (faultproofs) in $(( ($(date +%s) - started) / 60 )) min"
  exit 0
fi
# The L2 starts on the node release before the current one, and is upgraded to it on the
# running chain before the bridge's checks, the drills and the fork run on it.
L2_RELEASE=previous step up
for target in k8s-check k8s-l1-check k8s-l2-check l2-upgrade; do step "$target"; done

want="$(jq -r '.block' .devnet/vault/record/deployment.json)"
n=0
until fin="$(curl -sf -m 3 -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_getBlockByNumber","params":["finalized",false]}' \
  http://127.0.0.1:28545 | jq -r '.result.number // "0x0"')" && [ "$((fin))" -ge "$want" ]; do
  [ "$n" -lt 1800 ] || { echo "e2e: FAIL: the verifier's finalized block has not passed the vault's block $want after 30 min"; exit 1; }
  sleep 15; n=$((n + 15))
done
echo "== e2e: the vault's deployment block $want is final after $n s"
# The indexer takes the newly final blocks on its next step.
sleep 60

for target in bridge-check deposit-check withdrawal-check alert-drill bridge-drill drill-forced-tx drill-bad-proposal l2-fork-check drill-verifier-rebuild drill-sequencer-failover; do step "$target"; done
if [ "$part" = all ]; then
  for target in kona-prestate drill-kona-game drill-kona-step; do step "$target"; done
fi
step status
echo "e2e: ok ($part) in $(( ($(date +%s) - started) / 60 )) min"
