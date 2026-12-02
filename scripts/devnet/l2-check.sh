#!/usr/bin/env bash
# Shows that the L2 works: op-reth answers with the L2 chain id, the unsafe head
# advances at the 2 s block time, op-node follows the L1, op-reth and op-node agree on
# the head, the safe head advances because the batcher posts batches, those batches are
# blob transactions to the batch inbox, and both clients agree on the safe block. Then
# the verifier: it is connected to the sequencer by the expected peer IDs, catches up,
# and has the same blocks and state, with its safe head derived from the L1 on its own.
# Waits up to 120 s for the first L2 block, 4 min for the safe head and 4 min for the
# verifier to catch up.
set -euo pipefail

# L2_EL, L2_NODE, L2_VER_EL, L2_VER_NODE and L1_EL point it at another devnet, such as
# the one on Kubernetes, with L2_ROLLUP, L2_SEQ_PEERS and L2_VER_PEER for that
# deployment's rollup.json and the peer IDs its node keys give.
EL="${L2_EL:-http://127.0.0.1:18545}"
NODE="${L2_NODE:-http://127.0.0.1:19545}"
L1="${L1_EL:-http://127.0.0.1:8545}"
VER_EL="${L2_VER_EL:-http://127.0.0.1:28545}"
VER_NODE="${L2_VER_NODE:-http://127.0.0.1:29545}"
EXPECTED_CHAIN_ID="0x66a44" # 420420
LOOKBACK=100                # L1 blocks searched for batches, 5 min at 3 s

root="$(git rev-parse --show-toplevel)"
batcher="$(jq -r '.[] | select(.role == "batcher") | .address' "$root/.devnet/l2/keys/addresses.json" | tr 'A-F' 'a-f')"
inbox="$(jq -r '.batch_inbox_address' "${L2_ROLLUP:-$root/.devnet/l2/deployer/rollup.json}" | tr 'A-F' 'a-f')"

call() {
  curl -sf -m 3 -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" "$1"
}
fail() { echo "l2-check: FAIL: $*"; exit 1; }
status() { call "$NODE" optimism_syncStatus '[]' | jq -c '.result'; }
el_block() { printf '%d' "$(call "$EL" eth_blockNumber '[]' | jq -r '.result')"; }

waited=0
until call "$EL" eth_chainId '[]' >/dev/null 2>&1 && call "$NODE" optimism_syncStatus '[]' >/dev/null 2>&1; do
  [ "$waited" -lt 120 ] || fail "op-reth or op-node does not answer after 120 s"
  sleep 5; waited=$((waited + 5))
done

# After a start or restart op-node answers before it has read the L1 head (it polls the
# L1 over HTTP), and reports head_l1 and the L1 origin as 0 until then. Measure only
# once it sees the L1.
until [ "$(status | jq -r '.head_l1.number')" -gt 0 ] && [ "$(status | jq -r '.unsafe_l2.l1origin.number')" -gt 0 ]; do
  [ "$waited" -lt 120 ] || fail "op-node has not read the L1 head after 120 s"
  sleep 2; waited=$((waited + 2))
done

chain_id="$(call "$EL" eth_chainId '[]' | jq -r '.result')"
[ "$chain_id" = "$EXPECTED_CHAIN_ID" ] || fail "chain id $chain_id, expected $EXPECTED_CHAIN_ID"
echo "op-reth          answers, chain id 420420"

until [ "$(el_block)" -gt 0 ]; do
  [ "$waited" -lt 120 ] || fail "no L2 block after 120 s"
  sleep 5; waited=$((waited + 5))
done

s1="$(status)"; b1="$(el_block)"
sleep 10
s2="$(status)"; b2="$(el_block)"
u1="$(printf '%s' "$s1" | jq -r '.unsafe_l2.number')"
u2="$(printf '%s' "$s2" | jq -r '.unsafe_l2.number')"
[ "$b2" -gt "$b1" ] || fail "op-reth head did not advance ($b1 -> $b2)"
[ "$u2" -gt "$u1" ] || fail "unsafe head did not advance ($u1 -> $u2)"
echo "progress         L2 blocks $b1 -> $b2 in 10 s (block time 2 s)"

o1="$(printf '%s' "$s1" | jq -r '.unsafe_l2.l1origin.number')"
o2="$(printf '%s' "$s2" | jq -r '.unsafe_l2.l1origin.number')"
head_l1="$(printf '%s' "$s2" | jq -r '.head_l1.number')"
[ "$o2" -ge "$o1" ] && [ "$head_l1" -gt 0 ] || fail "op-node does not follow the L1 (origin $o1 -> $o2, head_l1 $head_l1)"
echo "l1               op-node sees L1 head $head_l1; L2 head's L1 origin $o2"

# The three sequencers answer behind one address: the op-reth that answers may have the
# block a moment after the op-node that reported it.
t=0
until el_hash="$(call "$EL" eth_getBlockByNumber "[\"0x$(printf '%x' "$u2")\", false]" | jq -r '.result.hash // empty')" && [ -n "$el_hash" ]; do
  [ "$t" -lt 10 ] || fail "op-reth has no block $u2 10 s after op-node reported it"
  sleep 1; t=$((t + 1))
done
node_hash="$(printf '%s' "$s2" | jq -r '.unsafe_l2.hash')"
[ "$el_hash" = "$node_hash" ] || fail "block $u2: op-reth $el_hash, op-node $node_hash"
echo "agreement        block $u2 has the same hash in op-reth and op-node"

# Safe means derived from batches on the L1. The first batch needs one channel duration
# (30 s) plus inclusion; after that the safe head moves with every batch.
safe_num() { status | jq -r '.safe_l2.number'; }
t=0
until [ "$(safe_num)" -gt 0 ]; do
  [ "$t" -lt 240 ] || fail "safe head still at genesis after 240 s; no batch derived from the L1"
  sleep 5; t=$((t + 5))
done
safe1="$(safe_num)"; t=0
until [ "$(safe_num)" -gt "$safe1" ]; do
  [ "$t" -lt 120 ] || fail "safe head stuck at $safe1 for 120 s"
  sleep 5; t=$((t + 5))
done
s3="$(status)"
safe="$(printf '%s' "$s3" | jq -r '.safe_l2.number')"
final="$(printf '%s' "$s3" | jq -r '.finalized_l2.number')"
unsafe="$(printf '%s' "$s3" | jq -r '.unsafe_l2.number')"
[ "$safe" -le "$unsafe" ] || fail "safe $safe is ahead of unsafe $unsafe"
echo "safe             $safe1 -> $safe; unsafe $unsafe, finalized $final"

safe_hash="$(printf '%s' "$s3" | jq -r '.safe_l2.hash')"
el_safe_hash="$(call "$EL" eth_getBlockByNumber "[\"0x$(printf '%x' "$safe")\", false]" | jq -r '.result.hash')"
[ "$safe_hash" = "$el_safe_hash" ] || fail "safe block $safe: op-node $safe_hash, op-reth $el_safe_hash"
echo "safe agreement   block $safe has the same hash in op-reth and op-node"

# Every transaction from the batcher to the inbox in the last LOOKBACK L1 blocks: count
# them by type. Type 0x3 carries blobs; anything else means batches went as calldata.
l1_head="$(printf '%d' "$(call "$L1" eth_blockNumber '[]' | jq -r '.result')")"
from=$((l1_head > LOOKBACK ? l1_head - LOOKBACK : 0))
types="$(
  n="$from"
  while [ "$n" -le "$l1_head" ]; do
    call "$L1" eth_getBlockByNumber "[\"0x$(printf '%x' "$n")\", true]" |
      jq -r --arg from "$batcher" --arg to "$inbox" \
        '.result.transactions[] | select((.from | ascii_downcase) == $from and ((.to // "") | ascii_downcase) == $to) | .type'
    n=$((n + 1))
  done
)"
blob_txs="$(printf '%s\n' "$types" | grep -c '^0x3$' || true)"
other_txs=$(($(printf '%s\n' "$types" | grep -c . || true) - blob_txs))
[ "$blob_txs" -gt 0 ] || fail "no blob transaction from the batcher to the inbox in L1 blocks $from-$l1_head"
[ "$other_txs" -eq 0 ] || fail "$other_txs batcher transactions without blobs in L1 blocks $from-$l1_head"
echo "batches          $blob_txs blob transactions from the batcher to the inbox in L1 blocks $from-$l1_head, none as calldata"

# Verifier. Peer IDs come from the node keys (k8s-l2.sh); each op-node must announce
# the ID its key gives, and the verifier must be connected to every sequencer.
seq_peers="${L2_SEQ_PEERS:-$(tr '\n' ' ' <"$root/.devnet/l2/sequencer/peer-ids")}"
ver_peer="${L2_VER_PEER:-$(cat "$root/.devnet/l2/verifier/peer-id")}"
t=0
until call "$VER_EL" eth_chainId '[]' >/dev/null 2>&1 && call "$VER_NODE" optimism_syncStatus '[]' >/dev/null 2>&1; do
  [ "$t" -lt 120 ] || fail "verifier op-reth or op-node does not answer after 120 s"
  sleep 5; t=$((t + 5))
done
ver_chain="$(call "$VER_EL" eth_chainId '[]' | jq -r '.result')"
[ "$ver_chain" = "$EXPECTED_CHAIN_ID" ] || fail "verifier chain id $ver_chain, expected $EXPECTED_CHAIN_ID"
got="$(call "$NODE" opp2p_self '[]' | jq -r '.result.peerID')"
case " $seq_peers " in *" $got "*) ;; *) fail "a sequencer announces peer $got, none of the sequencers' keys gives it" ;; esac
got="$(call "$VER_NODE" opp2p_self '[]' | jq -r '.result.peerID')"
[ "$got" = "$ver_peer" ] || fail "verifier announces peer $got, its key gives $ver_peer"
for seq_peer in $seq_peers; do
  t=0
  until call "$VER_NODE" opp2p_peers '[true]' | jq -e --arg p "$seq_peer" '.result.peers | has($p)' >/dev/null 2>&1; do
    [ "$t" -lt 60 ] || fail "verifier is not connected to the sequencer peer $seq_peer"
    sleep 5; t=$((t + 5))
  done
done
echo "verifier peers   connected to the $(wc -w <<<"$seq_peers" | tr -d ' ') sequencers; peer IDs match the node keys"

# Catching up: the verifier derives the batched blocks from the L1 and takes newer blocks
# from gossip; blocks newer than its safe head attach once the batches between them land.
vstatus() { call "$VER_NODE" optimism_syncStatus '[]' | jq -c '.result'; }
t=0
while :; do
  seq_unsafe="$(status | jq -r '.unsafe_l2.number')"
  ver_unsafe="$(vstatus | jq -r '.unsafe_l2.number')"
  [ $((seq_unsafe - ver_unsafe)) -le 5 ] && break
  [ "$t" -lt 240 ] || fail "verifier unsafe $ver_unsafe is $((seq_unsafe - ver_unsafe)) blocks behind the sequencer after 240 s"
  sleep 5; t=$((t + 5))
done
echo "verifier sync    unsafe $ver_unsafe, sequencer $seq_unsafe"

t=0
until [ "$(vstatus | jq -r '.safe_l2.number')" -gt "$safe" ]; do
  [ "$t" -lt 120 ] || fail "verifier safe head did not pass $safe in 120 s"
  sleep 5; t=$((t + 5))
done
vs="$(vstatus)"
ver_safe="$(printf '%s' "$vs" | jq -r '.safe_l2.number')"
ver_unsafe="$(printf '%s' "$vs" | jq -r '.unsafe_l2.number')"
echo "verifier safe    $ver_safe, derived from the L1 by the verifier itself"

# Same blocks and same state: compare hash and state root of the verifier's safe and
# unsafe heads with the sequencer's blocks at the same numbers.
for n in "$ver_safe" "$ver_unsafe"; do
  q="[\"0x$(printf '%x' "$n")\", false]"
  a="$(call "$EL" eth_getBlockByNumber "$q" | jq -r '.result | .hash + " " + .stateRoot')"
  b="$(call "$VER_EL" eth_getBlockByNumber "$q" | jq -r '.result | .hash + " " + .stateRoot')"
  [ "$a" = "$b" ] || fail "block $n: sequencer $a, verifier $b"
done
echo "verifier state   blocks $ver_safe (safe) and $ver_unsafe (unsafe): same hash and state root as the sequencer"
echo "l2-check: ok"
