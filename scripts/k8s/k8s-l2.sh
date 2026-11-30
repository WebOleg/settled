#!/usr/bin/env bash
# Starts the devnet L2 on the Kubernetes cluster (infra/k8s/l2), on the cluster's L1:
# tops up the role accounts on that L1 (cmd/l2-fund), makes once the secrets that belong
# to this L2 (an engine API secret per op-node and op-reth pair, a node key per op-node)
# in .devnet/l2/sequencer and verifier, writes the intent (cmd/l2-intent) and the L1 chain
# config op-node takes (scripts/devnet/l1-chain-config.sh, from the cluster's L1
# genesis), loads them and the role keys as ConfigMaps and Secrets, each key in the
# Secret of the one workload that uses it, applies the manifests with their images
# promoted into the internal registry (scripts/lib/supply.sh), waits for the Job
# that deploys the contracts, keeps what it printed (rollup.json, the L1 addresses, the
# game factory, the L1's genesis hash) as the ConfigMap l2-deployment and in
# .devnet/l2/deployer for the tools on this machine, with each node's peer ID, and waits
# for every part to be ready. Run again, it changes nothing that is in place; a deployment
# made on an L1 that has since been made again is refused. With --reset, deletes the L2,
# its volumes, ConfigMaps and Secrets, and what it wrote in .devnet/l2; the role keys
# are kept.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
k8s_tools
ns=settled-l2
state=".devnet/l2"
keys=".devnet/l2/keys"
L1_RPC="http://127.0.0.1:8545"
made_by="settled/made-by=k8s-l2"
opd="us-docker.pkg.dev/oplabs-tools-artifacts/images/op-deployer:v0.9.0@sha256:887ddaae8130c0510c6d4c8bc523d09f0d33c40696bee0e80c6a3dc243a0e7c8"
fail() { echo "k8s-l2: $*"; exit 1; }

forget() {
  case "$PWD/$state" in */.devnet/l2) rm -rf "$state/deployer" "$state/sequencer" "$state/verifier" ;; *) fail "refusing to delete $state" ;; esac
}
# --forget: only this L2's files in .devnet/l2, for a cluster already deleted (make reset).
if [ "${1:-}" = "--forget" ]; then
  forget
  echo "k8s-l2: removed the L2's files in .devnet/l2 (role keys kept)"
  exit 0
fi
if [ "${1:-}" = "--reset" ]; then
  "$K8S_BIN/kustomize" build infra/k8s/l2 | kc delete --ignore-not-found --wait=true -f - >/dev/null
  kc -n "$ns" delete pvc --all --wait=true >/dev/null
  kc -n "$ns" delete configmap,secret -l "$made_by" --ignore-not-found >/dev/null
  forget
  echo "k8s-l2: removed the L2, its volumes, ConfigMaps, Secrets and its files in .devnet/l2 (role keys kept)"
  exit 0
fi

rpc() {
  curl -sf -m 5 -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}" "$L1_RPC" | jq -r '.result'
}
l1_hash="$(rpc eth_getBlockByNumber '["0x0", false]' | jq -r '.hash')" || fail "the cluster's L1 does not answer on $L1_RPC; make k8s-l1-up"
[ -n "$l1_hash" ] && [ "$l1_hash" != null ] || fail "the cluster's L1 has no genesis block on $L1_RPC"
recorded="$(kc -n "$ns" get configmap l2-deployment -o jsonpath='{.data.l1-genesis-hash}' 2>/dev/null || true)"
[ -z "$recorded" ] || [ "$recorded" = "$l1_hash" ] \
  || fail "the L2 on the cluster was deployed on another L1 (genesis $recorded, now $l1_hash); make k8s-l2-reset"

# GNU stat first: on Linux `stat -f` reads the file system, not the file, and succeeds.
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
want_mode() { [ "$(mode "$1")" = "$2" ] || fail "$1 has mode $(mode "$1"), want $2"; }
[ -f "$keys/addresses.json" ] || fail "no role keys; make l2-keys"
want_mode "$keys" 700
for role in deployer batcher sequencer proposer; do
  [ -f "$keys/$role.key" ] || fail "no $role key; make l2-keys"
  want_mode "$keys/$role.key" 600
done

scripts/devnet/l2-fund.sh -rpc "$L1_RPC" | sed 's/^/k8s-l2: /'

# The secrets of this cluster's L2, made once: 32 random bytes as hex, mode 600. One
# engine API secret per pair, so one node's credentials cannot drive the other engine;
# fixed node keys give fixed peer IDs, so the verifier is given the sequencer's address
# before either starts.
mkdir -p "$state/sequencer" "$state/verifier" "$state/deployer"
chmod 700 "$state" "$state/sequencer" "$state/verifier" "$state/deployer"
for f in sequencer/jwt.hex verifier/jwt.hex sequencer/p2p.key verifier/p2p.key; do
  [ -f "$state/$f" ] || { (umask 077 && openssl rand -hex 32 >"$state/$f"); echo "k8s-l2: created $f"; }
  want_mode "$state/$f" 600
done
seq_peer="$(go run ./cmd/l2-peer-id "$state/sequencer/p2p.key")"
ver_peer="$(go run ./cmd/l2-peer-id "$state/verifier/p2p.key")"

version="$(docker run --rm --entrypoint op-deployer "$opd" --version | awk '{print $3}')"
[ -n "$version" ] || fail "could not read op-deployer's version"
go run ./cmd/l2-intent --addresses "$keys/addresses.json" --op-deployer-version "$version" \
  --out "$state/deployer/intent.toml" >/dev/null
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"
kc -n settled-l1 exec geth-0 -c geth -- cat /genesis/metadata/genesis.json >"$tmp/l1-genesis.json" \
  || fail "could not read the L1's genesis from geth-0"
scripts/devnet/l1-chain-config.sh "$tmp/l1-genesis.json" >"$state/sequencer/l1-chain-config.json"

apply_made() { k8s_made "$ns" "$made_by" "$@"; }
# A role key as one value, its whitespace removed, from a file of mode 600 in a folder of
# mode 700: never on a command line.
role_key() {
  (umask 077 && tr -d '[:space:]' <"$keys/$1.key" >"$tmp/$1")
  apply_made secret "l2-$1-key" --from-file=key="$tmp/$1"
}
apply_made configmap l2-intent --from-file=intent.toml="$state/deployer/intent.toml"
apply_made configmap l2-l1-chain-config --from-file=l1-chain-config.json="$state/sequencer/l1-chain-config.json"
apply_made configmap l2-peers --from-literal=sequencer-peer="$seq_peer" --from-literal=verifier-peer="$ver_peer" \
  --from-literal=sequencer-address="/dns4/op-node.$ns.svc.cluster.local/tcp/9222/p2p/$seq_peer"
apply_made secret l2-deployer-key --from-file=deployer.key="$keys/deployer.key"
apply_made secret l2-sequencer --from-file=jwt.hex="$state/sequencer/jwt.hex" --from-file=p2p.key="$state/sequencer/p2p.key"
apply_made secret l2-verifier --from-file=jwt.hex="$state/verifier/jwt.hex" --from-file=p2p.key="$state/verifier/p2p.key"
for role in sequencer batcher proposer; do role_key "$role"; done

# L2_RELEASE=previous starts a new L2 on the node release before the current one
# (infra/k8s/l2-previous), for make e2e to upgrade it by the checklist
# (scripts/upgrades/l2-node-upgrade.sh). Only a new L2: a running chain never moves back
# to an older release, whose op-reth may not read the database a newer one wrote.
manifests=infra/k8s/l2
if [ "${L2_RELEASE:-}" = previous ]; then
  if kc -n "$ns" get statefulset op-reth >/dev/null 2>&1; then
    fail "L2_RELEASE=previous is for a new L2; this one runs, and is not moved back"
  fi
  manifests=infra/k8s/l2-previous
  echo "k8s-l2: a new L2 on the previous node release (infra/k8s/l2-previous)"
elif [ -n "${L2_RELEASE:-}" ]; then
  fail "L2_RELEASE is previous or unset, not ${L2_RELEASE}"
fi
rendered="$(k8s_render "$manifests")" || fail "the L2's manifests, for the internal registry, do not hold to the rules"
k8s_apply "$rendered"
# The Job completes or fails; either ends the wait, which gives up after 15 minutes.
n=0
while :; do
  job="$(kc -n "$ns" get job l2-deploy -o jsonpath='{.status.succeeded} {.status.failed}')"
  case "$job" in 1\ *) break ;; *\ [1-9]*) n=900 ;; esac
  if [ "$n" -ge 900 ]; then
    kc -n "$ns" logs job/l2-deploy --all-containers --tail=40 || true
    fail "the deploy Job did not complete"
  fi
  sleep 5; n=$((n + 5))
done
kc -n "$ns" logs job/l2-deploy -c deploy | sed 's/^/k8s-l2: /'
out="$(kc -n "$ns" logs job/l2-deploy -c print)"
awk '/^--- rollup.json$/{f=1; next} /^--- /{f=0} f' <<<"$out" >"$tmp/rollup.json"
awk '/^--- l1-addresses.json$/{f=1; next} /^--- /{f=0} f' <<<"$out" >"$tmp/l1-addresses.json"
jq -e '.batch_inbox_address' "$tmp/rollup.json" >/dev/null || fail "the deploy Job printed no rollup.json"
dgf="$(jq -r '.DisputeGameFactoryProxy // empty' "$tmp/l1-addresses.json")"
[ -n "$dgf" ] || fail "the deploy Job printed no DisputeGameFactoryProxy"
# The tools on this machine read the deployment and the peer IDs from .devnet/l2
# (l2-check, l2-verify, l2-games, the vault's).
cp "$tmp/rollup.json" "$state/deployer/rollup.json"
cp "$tmp/l1-addresses.json" "$state/deployer/l1-addresses.json"
printf '%s\n' "$l1_hash" >"$state/deployer/l1-genesis-hash"
printf '%s\n' "$seq_peer" >"$state/sequencer/peer-id"
printf '%s\n' "$ver_peer" >"$state/verifier/peer-id"
if [ -z "$recorded" ]; then
  apply_made configmap l2-deployment --from-file=rollup.json="$tmp/rollup.json" \
    --from-file=l1-addresses.json="$tmp/l1-addresses.json" --from-literal=game-factory="$dgf" \
    --from-literal=l1-genesis-hash="$l1_hash"
fi
k8s_rollout "$ns" 600s op-reth op-node op-batcher verifier-op-reth verifier-op-node op-proposer || fail "the L2 is not ready"
# genesis.json, 9.5 MB, for l2-verify on this machine: read from the deployment's volume
# through op-reth, which mounts it read-only.
kc -n "$ns" exec op-reth-0 -c op-reth -- cat /deployment/genesis.json >"$tmp/genesis.json" \
  || fail "could not read genesis.json from op-reth-0"
jq -e '.config.chainId' "$tmp/genesis.json" >/dev/null || fail "genesis.json from op-reth-0 is not a genesis"
mv "$tmp/genesis.json" "$state/deployer/genesis.json"
echo "k8s-l2: ok, $(kc -n "$ns" get pods --no-headers | awk '{print $1 " " $3}' | tr '\n' ';' | sed 's/;$//; s/;/, /g')"
