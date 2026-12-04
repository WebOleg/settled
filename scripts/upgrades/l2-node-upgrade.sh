#!/usr/bin/env bash
# Moves every node of the running L2 to the release the devnet's manifests pin
# (infra/k8s/l2), one at a time, by the checklist in docs/upgrades/node-release.md: the
# verifier first, op-reth then op-node, and only once it follows the sequencers again,
# the three sequencers, one pair at a time: 2, 1, then 0. A pair whose conductor leads
# hands the lead to another first, and its conductor is paused while it restarts and
# resumed once it has caught up (docs/drills/sequencer-failover.md), so blocks never stop.
# Each step applies the manifests as they render for the internal registry (promoted
# and signed, scripts/lib/k8s.sh), the sequencers' behind a partition lowered one pod at
# a time, and shows what changed: the version each node reports, and that it is in step,
# hash for hash. A step is done only once the node reports the release its image is
# tagged with. A node already on the release is left as it is. make e2e starts the L2 on
# the previous release (L2_RELEASE=previous) and runs this; on a devnet already on the
# release it changes nothing.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
# shellcheck source=scripts/lib/conductor.sh
. scripts/lib/conductor.sh
k8s_tools
ns=settled-l2
SEQ_EL="http://127.0.0.1:18545"
SEQ_NODE="http://127.0.0.1:19545"
VER_EL="http://127.0.0.1:28545"
VER_NODE="http://127.0.0.1:29545"
fail() { echo "l2-node-upgrade: FAIL: $*"; exit 1; }
call() { curl -sf -m 5 -H 'Content-Type: application/json' -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" "$1"; }
head_of() { call "$1" optimism_syncStatus '[]' 2>/dev/null | jq -r --arg h "$2" '.result[$h].number // empty' || true; }
hash_at() { call "$1" eth_getBlockByNumber "[\"$(printf '0x%x' "$2")\",false]" 2>/dev/null | jq -r '.result.hash // empty' || true; }
el_version() { call "$1" web3_clientVersion '[]' 2>/dev/null | jq -r '.result // empty' || true; }
node_version() { call "$1" optimism_version '[]' 2>/dev/null | jq -r '.result // empty' || true; }
num() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

# pick <name> [<manifests>]: the StatefulSet of that name out of the manifests, the
# rendered ones by default.
pick() {
  awk -v want="$1" '
    function flush() { if (sts && name == want) printf "%s", buf; buf = ""; sts = 0; name = "" }
    /^---$/ { flush(); next }
    { buf = buf $0 "\n"; if ($0 == "kind: StatefulSet") sts = 1; if (name == "" && $0 ~ /^  name: /) { name = $0; sub(/^  name: /, "", name) } }
    END { flush() }' <<<"${2:-$rendered}"
}
image_in() { awk '/^ *(- )?image: / { sub(/^ *(- )?image: /, ""); print; exit }' <<<"$1"; }
# release <name>: the release the manifests pin for that StatefulSet, the tag of its
# image (the rendered manifests name the internal registry's copy by digest alone).
release() { image_in "$(pick "$1" "$manifests")" | sed -n 's#^.*:\(v[0-9][^@]*\)@sha256:[0-9a-f]*$#\1#p'; }
# reports <name> [<i>]: the version the node of that StatefulSet reports; for the
# sequencers, pod i's.
reports() {
  case "$1" in
    verifier-op-reth) el_version "$VER_EL" ;;
    verifier-op-node) node_version "$VER_NODE" ;;
    op-reth) _pf_rpc "$ns" "op-reth-$2" 8545 web3_clientVersion '[]' 2>/dev/null | jq -r '. // empty' || true ;;
    op-node) sequencer_rpc "$ns" "$2" optimism_version '[]' 2>/dev/null | jq -r '. // empty' || true ;;
  esac
}
# seq_head <i> [<head>]: op-node i's head (unsafe_l2 by default).
seq_head() { sequencer_rpc "$ns" "$1" optimism_syncStatus '[]' 2>/dev/null | jq -r --arg h "${2:-unsafe_l2}" '.[$h].number // empty' || true; }
# pod_on <pod> <statefulset>: the pod runs the StatefulSet's newest spec and is ready.
pod_on() {
  [ "$(kc -n "$ns" get pod "$1" -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null)" = \
    "$(kc -n "$ns" get statefulset "$2" -o jsonpath='{.status.updateRevision}')" ] &&
    [ "$(kc -n "$ns" get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]
}
partition() {
  local s
  for s in op-reth op-node; do
    kc -n "$ns" patch statefulset "$s" --type=merge -p "{\"spec\":{\"updateStrategy\":{\"type\":\"RollingUpdate\",\"rollingUpdate\":{\"partition\":$1}}}}" >/dev/null ||
      fail "could not set $s's partition to $1"
  done
}
# on <version> <release>: op-reth reports op-reth/<release>-<commit>/<target>, op-node
# <release> or <release>-<meta>.
on() { [[ "$1" == "$2" || "$1" == "$2"-* || "$1" == */"$2"-* || "$1" == */"$2"/* ]]; }
running() { kc -n "$ns" get statefulset "$1" -o jsonpath='{.spec.template.spec.containers[0].image}'; }

# in_step <label>: waits until the verifier's unsafe head is within 5 blocks of the
# sequencer's and its safe head has passed <from>, then checks one block both hold.
in_step() {
  local from="$1" t0 s v vs n a b
  t0="$(date +%s)"
  while :; do
    s="$(head_of "$SEQ_NODE" unsafe_l2)"; v="$(head_of "$VER_NODE" unsafe_l2)"; vs="$(head_of "$VER_NODE" safe_l2)"
    if num "$s" && num "$v" && num "$vs" && [ $((s - v)) -lt 5 ] && [ "$vs" -gt "$from" ]; then break; fi
    [ $(($(date +%s) - t0)) -lt 600 ] || fail "the verifier is not in step after 600 s: unsafe ${v:-?} of ${s:-?}, safe ${vs:-?}, want past $from"
    sleep 3
  done
  n=$((v - 2))
  # The op-reth Service spreads calls over the three sequencers' op-reth, and one just
  # restarted may not hold block n yet: ask again for up to 30 s, until both answer the
  # same. Two different hashes for 30 s are a fork, and fail.
  t1="$(date +%s)"
  while :; do
    a="$(hash_at "$SEQ_EL" "$n")"; b="$(hash_at "$VER_EL" "$n")"
    if [ -n "$a" ] && [ "$a" = "$b" ]; then break; fi
    [ $(($(date +%s) - t1)) -lt 30 ] || fail "block $n: the sequencer has ${a:-nothing}, the verifier ${b:-nothing}"
    sleep 1
  done
  echo "in step          unsafe $v of the sequencer's $s, safe $vs; block $n the same on both, $(($(date +%s) - t0)) s after the step"
}

rendered="$(k8s_render infra/k8s/l2)" || fail "the L2's manifests, for the internal registry, do not hold to the rules"
manifests="$("$K8S_BIN/kustomize" build infra/k8s/l2)"
for s in verifier-op-reth verifier-op-node op-reth op-node; do
  [ -n "$(release "$s")" ] || fail "no release tag on the image of $s in infra/k8s/l2"
done

echo "== Before =="
echo "sequencers       $(for i in 0 1 2; do printf '%s %s; ' "$(reports op-reth "$i")" "$(reports op-node "$i")"; done)"
echo "verifier         $(el_version "$VER_EL"), op-node $(node_version "$VER_NODE")"
safe_now="$(head_of "$VER_NODE" safe_l2)"
num "$safe_now" || fail "the verifier's op-node does not answer on $VER_NODE"
in_step "$((safe_now - 1))"

for s in verifier-op-reth verifier-op-node; do
  doc="$(pick "$s")"
  [ -n "$doc" ] || fail "no StatefulSet $s in the manifests"
  want="$(image_in "$doc")"
  echo
  echo "== $s =="
  if [ "$(running "$s")" = "$want" ]; then
    echo "already          on the release: ${want##*/}"
    continue
  fi
  to="$(release "$s")"
  was="$(reports "$s")"
  [ -n "$was" ] || fail "$s does not report its version before the step"
  safe_before="$(head_of "$VER_NODE" safe_l2)"; head_before="$(head_of "$SEQ_NODE" unsafe_l2)"
  if ! num "$safe_before" || ! num "$head_before"; then fail "the L2 does not answer before $s"; fi
  t0="$(date +%s)"
  kc apply -f - >/dev/null <<<"$doc" || fail "could not apply $s"
  k8s_rollout "$ns" 600s "$s" || fail "$s did not come back on the release"
  # Ready is not yet answering: the step is done when the node reports the release.
  until is="$(reports "$s")"; [ -n "$is" ] && on "$is" "$to"; do
    [ $(($(date +%s) - t0)) -lt 600 ] || fail "$s reports ${is:-nothing} 600 s after the step, not $to"
    sleep 1
  done
  echo "upgraded         $s: $was -> $is, $(($(date +%s) - t0)) s after the step"
  in_step "$safe_before"
done

# The sequencers, pair by pair, behind a partition: the new spec is applied with every
# pod held back, then the partition is lowered to let one pair at a time through.
seq_docs="$(pick op-reth)
---
$(pick op-node)"
if [ "$(running op-reth)" = "$(image_in "$(pick op-reth)")" ] && [ "$(running op-node)" = "$(image_in "$(pick op-node)")" ] &&
  pod_on op-reth-0 op-reth && pod_on op-node-0 op-node; then
  echo
  echo "== sequencers =="
  echo "already          on the release: $(image_in "$(pick op-node)" | sed 's#.*/##')"
  # A run stopped midway may have left a conductor paused: the cluster made whole again.
  conductor_form "$ns" | tail -1 || fail "the conductor cluster is not whole"
else
  partition 3
  kc apply -f - >/dev/null <<<"$seq_docs" || fail "could not apply the sequencers"
  for i in 2 1 0; do
    echo
    echo "== sequencer $i (op-reth-$i, op-node-$i) =="
    leader="$(conductor_leader "$ns")" || fail "no one conductor leads before sequencer $i"
    if [ "$leader" = "$i" ]; then
      t0="$(date +%s)"
      conductor_rpc "$ns" "$i" conductor_transferLeader '[]' >/dev/null || fail "op-conductor-$i did not hand over the lead"
      until leader="$(conductor_leader "$ns" 2>/dev/null)" && [ "$leader" != "$i" ] &&
        active="$(conductor_active "$ns" 2>/dev/null)" && [ "$active" = "$leader" ]; do
        [ $(($(date +%s) - t0)) -lt 120 ] || fail "the lead did not move off op-conductor-$i in 120 s"
        sleep 1
      done
      echo "handed over      op-conductor-$i to op-conductor-$leader, op-node-$leader sequences, $(($(date +%s) - t0)) s"
    fi
    active="$(conductor_active "$ns")" || fail "no one sequencer sequences before sequencer $i"
    conductor_rpc "$ns" "$i" conductor_pause '[]' >/dev/null || fail "could not pause op-conductor-$i"
    safe_before="$(head_of "$VER_NODE" safe_l2)"; head_before="$(seq_head "$active")"
    if ! num "$safe_before" || ! num "$head_before"; then fail "the L2 does not answer before sequencer $i"; fi
    t0="$(date +%s)"
    was="$(reports op-reth "$i") / op-node $(reports op-node "$i")"
    partition "$i"
    until pod_on "op-reth-$i" op-reth && pod_on "op-node-$i" op-node; do
      [ $(($(date +%s) - t0)) -lt 600 ] || fail "sequencer $i is not back on the new spec after 600 s"
      sleep 2
    done
    for s in op-reth op-node; do
      to="$(release "$s")"
      until is="$(reports "$s" "$i")"; [ -n "$is" ] && on "$is" "$to"; do
        [ $(($(date +%s) - t0)) -lt 600 ] || fail "$s-$i reports ${is:-nothing} 600 s after the step, not $to"
        sleep 1
      done
    done
    # Caught up: its unsafe head within 2 blocks of the sequencing one's, the same block.
    until a="$(seq_head "$active")" && b="$(seq_head "$i")" && num "$a" && num "$b" && [ $((a - b)) -le 2 ]; do
      [ $(($(date +%s) - t0)) -lt 600 ] || fail "sequencer $i is not caught up after 600 s: ${b:-?} of ${a:-?}"
      sleep 1
    done
    n=$((b - 1))
    x="$(_pf_rpc "$ns" "op-reth-$i" 8545 eth_getBlockByNumber "[\"$(printf '0x%x' "$n")\",false]" | jq -r '.hash // empty')"
    # The verifier hears of the block over p2p a moment later: wait up to 30 s for it.
    t1="$(date +%s)"
    until y="$(hash_at "$VER_EL" "$n")"; [ -n "$y" ] || [ $(($(date +%s) - t1)) -ge 30 ]; do sleep 1; done
    [ -n "$x" ] && [ "$x" = "$y" ] || fail "block $n: sequencer $i has ${x:-nothing}, the verifier ${y:-nothing}"
    conductor_rpc "$ns" "$i" conductor_resume '[]' >/dev/null || fail "could not resume op-conductor-$i"
    head_after="$(seq_head "$active")"
    echo "upgraded         $was -> $(reports op-reth "$i") / op-node $(reports op-node "$i"), caught up, its conductor resumed, $(($(date +%s) - t0)) s"
    echo "blocks           op-node-$active made blocks $head_before to $head_after while it restarted; block $n the same as the verifier's"
    in_step "$safe_before"
  done
  partition 0
  conductor_form "$ns" | tail -1 || fail "the conductor cluster is not whole after the upgrade"
fi

echo
echo "== After =="
for s in verifier-op-reth verifier-op-node; do
  [ "$(running "$s")" = "$(image_in "$(pick "$s")")" ] || fail "$s is not on the release"
  on "$(reports "$s")" "$(release "$s")" || fail "$s reports $(reports "$s"), not $(release "$s")"
done
for s in op-reth op-node; do
  [ "$(running "$s")" = "$(image_in "$(pick "$s")")" ] || fail "$s is not on the release"
  for i in 0 1 2; do
    pod_on "$s-$i" "$s" || fail "$s-$i does not run the release's spec"
    on "$(reports "$s" "$i")" "$(release "$s")" || fail "$s-$i reports $(reports "$s" "$i"), not $(release "$s")"
  done
done
echo "sequencers       $(for i in 0 1 2; do printf '%s %s; ' "$(reports op-reth "$i")" "$(reports op-node "$i")"; done)"
echo "verifier         $(el_version "$VER_EL"), op-node $(node_version "$VER_NODE")"
scripts/devnet/l2-check.sh >/tmp/l2-node-upgrade-check.txt 2>&1 || { tail -15 /tmp/l2-node-upgrade-check.txt; fail "l2-check fails after the upgrade"; }
tail -1 /tmp/l2-node-upgrade-check.txt
rm -f /tmp/l2-node-upgrade-check.txt
echo "l2-node-upgrade: ok"
