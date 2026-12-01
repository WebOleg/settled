#!/usr/bin/env bash
# challenger-up.sh: starts op-challenger (infra/k8s/challenger) beside the L2, for the
# L2's permissionless kona games (type 9, docs/faultproofs/game.md): its key, the
# dependency set of this one chain, the manifests rendered for the internal registry
# (the image promoted and its makers' provenance checked), then kona's interop prestate
# for this L2 (make kona-prestate) copied into its volume, which the pod waits for. Its
# network policies, with the L1's and the L2's, are applied first, so that a cluster
# made before them has them. A challenger running on that prestate is left as it is;
# any other, from an earlier L2 or one that did not start, is removed with its volume.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
k8s_tools
ns=settled-l2
keys=.devnet/l2/keys
made_by="settled/made-by=challenger-up"
fail() { echo "challenger-up: FAIL: $*"; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

hash="$(cat .devnet/kona/prestate-interop.hash 2>/dev/null || true)"
[[ "$hash" =~ ^0x[0-9a-f]{64}$ ]] || fail "no interop prestate for this L2: make kona-prestate first"
file=".devnet/kona/prestate-interop/$hash.bin.gz"
[ -s "$file" ] || fail "no $file"
l2="$(jq -r '.l2_chain_id' .devnet/l2/deployer/rollup.json)"

# The network policies that let it reach the L1 and the L2 live with theirs.
for m in infra/k8s/l1 infra/k8s/l2; do
  "$K8S_BIN/kustomize" build "$m" | awk '
    /^---$/ { if (np) printf "---\n%s", buf; buf = ""; np = 0; next }
    { buf = buf $0 "\n"; if ($0 == "kind: NetworkPolicy") np = 1 }
    END { if (np) printf "---\n%s", buf }' | kc apply -f - >/dev/null || fail "could not apply the network policies of $m"
done

# What runs now: on this prestate, and running, it stays; anything else goes, with its
# volume.
on="$(kc -n "$ns" exec op-challenger-0 -c op-challenger -- cat /data/prestates/ready 2>/dev/null || true)"
if kc -n "$ns" get statefulset op-challenger >/dev/null 2>&1 && [ "$on" != "$hash" ]; then
  echo "challenger-up: a challenger not running on prestate $hash; removed with its volume"
  kc -n "$ns" delete statefulset op-challenger --wait=true >/dev/null
  kc -n "$ns" delete pvc data-op-challenger-0 --wait=true >/dev/null
  on=""
fi

(umask 077 && tr -d '[:space:]' <"$keys/challenger.key" >"$tmp/challenger")
k8s_made "$ns" "$made_by" secret l2-challenger-key --from-file=key="$tmp/challenger" || fail "could not make the challenger's key"
jq -n --arg id "$l2" '{dependencies: {($id): {}}, overrideMessageExpiryWindow: 0}' >"$tmp/depset.json"
k8s_made "$ns" "$made_by" configmap l2-depset --from-file=depset.json="$tmp/depset.json" || fail "could not make the dependency set"
rendered="$(k8s_render infra/k8s/challenger)" || fail "the challenger's manifests, for the internal registry, do not hold to the rules"
k8s_apply "$rendered"

if [ "$on" != "$hash" ]; then
  # The pod waits in its first container for the prestate; it goes into the volume there.
  n=0
  until [ -n "$(kc -n "$ns" get pod op-challenger-0 -o jsonpath='{.status.initContainerStatuses[0].state.running}' 2>/dev/null)" ]; do
    [ "$n" -lt 300 ] || fail "op-challenger-0 does not wait for its prestate after 300 s"
    sleep 3; n=$((n + 3))
  done
  kc -n "$ns" cp "$file" "op-challenger-0:/data/prestates/$hash.bin.gz" -c wait-prestate >/dev/null || fail "could not copy the prestate in"
  size="$(kc -n "$ns" exec op-challenger-0 -c wait-prestate -- wc -c "/data/prestates/$hash.bin.gz" | awk '{print $1}')"
  [ "$size" = "$(wc -c <"$file" | tr -d ' ')" ] || fail "the prestate in the pod has $size bytes, not $(wc -c <"$file" | tr -d ' ')"
  kc -n "$ns" exec op-challenger-0 -c wait-prestate -- sh -c "echo $hash >/data/prestates/ready.tmp && mv /data/prestates/ready.tmp /data/prestates/ready"
  echo "challenger-up: prestate $hash ($size bytes) in the challenger's volume"
fi
k8s_rollout "$ns" 300s op-challenger || fail "op-challenger is not ready"
# Up is not enough: its flags and files are checked as it starts.
sleep 20
restarts="$(kc -n "$ns" get pod op-challenger-0 -o jsonpath='{.status.containerStatuses[0].restartCount}')"
if [ "$restarts" != 0 ]; then
  kc -n "$ns" logs op-challenger-0 -c op-challenger --previous --tail=30 || true
  fail "op-challenger restarted $restarts times"
fi
echo "challenger-up: ok, op-challenger plays type 9 with the challenger key on prestate $hash"
