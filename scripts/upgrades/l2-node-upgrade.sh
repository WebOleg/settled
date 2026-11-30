#!/usr/bin/env bash
# Moves every node of the running L2 to the release the devnet's manifests pin
# (infra/k8s/l2), one at a time, by the checklist in docs/upgrades/node-release.md: the
# verifier first, op-reth then op-node, and only once it follows the sequencer again,
# the sequencer, op-reth then op-node. Each step applies that one StatefulSet as the
# manifests render it for the internal registry (promoted and signed, scripts/lib/k8s.sh),
# waits for it, and shows what changed: the version the node reports, and that it is in
# step with the other node, hash for hash. A step is done only once the node reports
# the release its image is tagged with. A node already on the release is left as it
# is. make e2e starts the L2 on the previous release (L2_RELEASE=previous) and runs
# this; on a devnet already on the release it changes nothing.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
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
# reports <name>: the version the node of that StatefulSet reports.
reports() {
  case "$1" in
    verifier-op-reth) el_version "$VER_EL" ;; op-reth) el_version "$SEQ_EL" ;;
    verifier-op-node) node_version "$VER_NODE" ;; op-node) node_version "$SEQ_NODE" ;;
  esac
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
  a="$(hash_at "$SEQ_EL" "$n")"; b="$(hash_at "$VER_EL" "$n")"
  [ -n "$a" ] && [ "$a" = "$b" ] || fail "block $n: the sequencer has ${a:-nothing}, the verifier ${b:-nothing}"
  echo "in step          unsafe $v of the sequencer's $s, safe $vs; block $n the same on both, $(($(date +%s) - t0)) s after the step"
}

rendered="$(k8s_render infra/k8s/l2)" || fail "the L2's manifests, for the internal registry, do not hold to the rules"
manifests="$("$K8S_BIN/kustomize" build infra/k8s/l2)"
for s in verifier-op-reth verifier-op-node op-reth op-node; do
  [ -n "$(release "$s")" ] || fail "no release tag on the image of $s in infra/k8s/l2"
done

echo "== Before =="
echo "sequencer        $(el_version "$SEQ_EL"), op-node $(node_version "$SEQ_NODE")"
echo "verifier         $(el_version "$VER_EL"), op-node $(node_version "$VER_NODE")"
safe_now="$(head_of "$VER_NODE" safe_l2)"
num "$safe_now" || fail "the verifier's op-node does not answer on $VER_NODE"
in_step "$((safe_now - 1))"

for s in verifier-op-reth verifier-op-node op-reth op-node; do
  doc="$(pick "$s")"
  [ -n "$doc" ] || fail "no StatefulSet $s in the manifests"
  want="$(image_in "$doc")"
  echo
  echo "== $s =="
  if [ "$(running "$s")" = "$want" ]; then
    echo "already          on the release: ${want##*/}"
    continue
  fi
  case "$s" in verifier-*) node="$VER_NODE" ;; *) node="$SEQ_NODE" ;; esac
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
  if [ "$node" = "$SEQ_NODE" ]; then
    # The sequencer builds the blocks: how long it made none.
    until h="$(head_of "$SEQ_NODE" unsafe_l2)"; num "$h" && [ "$h" -gt $((head_before + 2)) ]; do
      [ $(($(date +%s) - t0)) -lt 600 ] || fail "the sequencer makes no block 600 s after $s"
      sleep 1
    done
    echo "blocks again     the sequencer past block $((head_before + 2)), $(($(date +%s) - t0)) s after the step"
  fi
  in_step "$safe_before"
done

echo
echo "== After =="
for s in verifier-op-reth verifier-op-node op-reth op-node; do
  [ "$(running "$s")" = "$(image_in "$(pick "$s")")" ] || fail "$s is not on the release"
  on "$(reports "$s")" "$(release "$s")" || fail "$s reports $(reports "$s"), not $(release "$s")"
done
echo "sequencer        $(el_version "$SEQ_EL"), op-node $(node_version "$SEQ_NODE")"
echo "verifier         $(el_version "$VER_EL"), op-node $(node_version "$VER_NODE")"
scripts/devnet/l2-check.sh >/tmp/l2-node-upgrade-check.txt 2>&1 || { tail -15 /tmp/l2-node-upgrade-check.txt; fail "l2-check fails after the upgrade"; }
tail -1 /tmp/l2-node-upgrade-check.txt
rm -f /tmp/l2-node-upgrade-check.txt
echo "l2-node-upgrade: ok"
