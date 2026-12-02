#!/usr/bin/env bash
# Drill: the leading sequencer's machine is lost (docs/drills/sequencer-failover.md). The
# three sequencers keep one leader by raft (docs/design/sequencer-ha.md). The leader's
# whole pair and its conductor are killed at once, without a grace period, as a machine
# that dies takes them. Another conductor must win the lead and start its op-node on the
# last block the cluster agreed on: blocks go on, no block the cluster had is replaced
# (no unsafe reorg), the verifier stays in step, and the batcher finds the new leader so
# the safe head goes on. Then, as the runbook says, the lost pair comes back with its
# conductor paused, is caught up, and its conductor is resumed: three voters again.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/conductor.sh
. scripts/lib/conductor.sh
ns=settled-l2
VER_EL="http://127.0.0.1:28545"
VER_NODE="http://127.0.0.1:29545"
fail() { echo "sequencer-failover: FAIL: $*"; exit 1; }
call() { curl -sf -m 5 -H 'Content-Type: application/json' -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" "$1"; }
head_of() { call "$1" optimism_syncStatus '[]' 2>/dev/null | jq -r --arg h "$2" '.result[$h].number // empty' || true; }
hash_at() { call "$1" eth_getBlockByNumber "[\"$(printf '0x%x' "$2")\",false]" 2>/dev/null | jq -r '.result.hash // empty' || true; }
seq_status() { sequencer_rpc "$ns" "$1" optimism_syncStatus '[]' 2>/dev/null || true; }
seq_hash_at() { _pf_rpc "$ns" "op-reth-$1" 8545 eth_getBlockByNumber "[\"$(printf '0x%x' "$2")\",false]" 2>/dev/null | jq -r '.hash // empty' || true; }
num() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

echo "== Before =="
conductor_form "$ns" | tail -1 || fail "the conductor cluster is not whole before the drill"
leader="$(conductor_leader "$ns")" || fail "no one conductor leads"
s="$(seq_status "$leader")"
head="$(jq -r '.unsafe_l2.number' <<<"$s")"; safe="$(jq -r '.safe_l2.number' <<<"$s")"
num "$head" || fail "op-node-$leader does not answer"
# The last blocks the leader made: none of them may be replaced.
kept=()
for k in 0 1 2; do kept[k]="$(seq_hash_at "$leader" $((head - 2 + k)))"; done
echo "leader           op-conductor-$leader, op-node-$leader sequences; unsafe $head, safe $safe"

echo
echo "== The leader's machine lost =="
t0="$(date +%s)"
kc -n "$ns" delete pod "op-conductor-$leader-0" "op-node-$leader" "op-reth-$leader" --grace-period=0 --force --wait=false >/dev/null 2>&1 ||
  fail "could not kill sequencer $leader"
echo "killed           op-conductor-$leader-0, op-node-$leader and op-reth-$leader, no grace period"

# A new leader, whose op-node sequences.
until new="$(conductor_leader "$ns" 2>/dev/null)" && [ "$new" != "$leader" ] &&
  active="$(conductor_active "$ns" 2>/dev/null)" && [ "$active" = "$new" ]; do
  [ $(($(date +%s) - t0)) -lt 120 ] || fail "no new leader sequences 120 s after the loss"
  sleep 1
done
elected=$(($(date +%s) - t0))
echo "new leader       op-conductor-$new, op-node-$new sequences, ${elected} s after the loss"

# Blocks go on past the last one the old leader made.
until h="$(jq -r '.unsafe_l2.number // empty' <<<"$(seq_status "$new")")" && num "$h" && [ "$h" -gt "$head" ]; do
  [ $(($(date +%s) - t0)) -lt 180 ] || fail "no block past $head 180 s after the loss"
  sleep 1
done
echo "blocks again     op-node-$new past block $head ($h), $(($(date +%s) - t0)) s after the loss"

# No unsafe reorg: every block the old leader had is the same on the new one and on the
# verifier.
for k in 0 1 2; do
  n=$((head - 2 + k))
  a="$(seq_hash_at "$new" "$n")"; b="$(hash_at "$VER_EL" "$n")"
  if [ -z "${kept[k]}" ] || [ "$a" != "${kept[k]}" ] || [ "$b" != "${kept[k]}" ]; then
    fail "block $n: the old leader had ${kept[k]:-nothing}, the new ${a:-nothing}, the verifier ${b:-nothing}"
  fi
done
echo "no reorg         blocks $((head - 2)) to $head the same on the old leader, the new one and the verifier"

# The verifier follows the new leader; the batcher finds it, so the safe head goes on.
until v="$(head_of "$VER_NODE" unsafe_l2)" && num "$v" && [ "$v" -gt "$h" ]; do
  [ $(($(date +%s) - t0)) -lt 240 ] || fail "the verifier does not follow the new leader past $h"
  sleep 2
done
echo "verifier         unsafe $v, past the new leader's block $h"
until vs="$(head_of "$VER_NODE" safe_l2)" && num "$vs" && [ "$vs" -gt "$head" ]; do
  [ $(($(date +%s) - t0)) -lt 600 ] || fail "the safe head is not past $head 600 s after the loss: the batcher has not found the new leader"
  sleep 5
done
echo "safe head        $vs, past the old leader's last block: the batcher posts the new leader's blocks, $(($(date +%s) - t0)) s after the loss"

echo
echo "== The lost sequencer back =="
t1="$(date +%s)"
k8s_rollout "$ns" 600s op-reth op-node "op-conductor-$leader" || fail "sequencer $leader did not come back"
[ "$(conductor_rpc "$ns" "$leader" conductor_paused '[]')" = true ] || fail "op-conductor-$leader came back unpaused"
until a="$(jq -r '.unsafe_l2.number // empty' <<<"$(seq_status "$new")")" && b="$(jq -r '.unsafe_l2.number // empty' <<<"$(seq_status "$leader")")" &&
  num "$a" && num "$b" && [ $((a - b)) -le 2 ]; do
  [ $(($(date +%s) - t1)) -lt 600 ] || fail "sequencer $leader is not caught up after 600 s"
  sleep 2
done
echo "caught up        op-node-$leader at $b, the leader at $a, $(($(date +%s) - t1)) s after it came back; its conductor paused"
conductor_form "$ns" | tail -1 || fail "the conductor cluster is not whole again"
echo "sequencer-failover: ok, the lead moved in ${elected} s and no block was replaced"
