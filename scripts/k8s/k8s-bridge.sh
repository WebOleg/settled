#!/usr/bin/env bash
# Starts the bridge on the Kubernetes cluster (infra/k8s/bridge): makes once the
# passwords, kms-dev's access keys (bridge-init.sh) and the signer's TLS certificates
# (cmd/signer-tls) in .devnet/bridge, loads each as a Secret of the one workload that
# reads it, builds kms-dev, the deposit indexer, the withdrawal signer and payer on the
# builder behind the egress proxy and pushes them to the cluster's internal registry,
# applies the manifests with those images signed and pinned by digest and the others
# promoted (scripts/lib/supply.sh), migrates the ledger (cmd/ledger-migrate,
# on 127.0.0.1:15432), deploys the vault on a new L2 (scripts/contracts/vault-deploy.sh,
# after a deposit that pays for it) and gives the payer its key in kms-dev with the
# operator role, keeps the vault's
# deployment record as the ConfigMap vault-record, and waits for every part. Run again,
# it changes nothing that is in place. With --reset, deletes the bridge, its volumes
# (the ledger, kms-dev's keys), Secrets and ConfigMaps; .devnet/bridge is kept.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
k8s_tools
ns=settled-bridge
made_by="settled/made-by=k8s-bridge"
b=.devnet/bridge
record=.devnet/vault/record/deployment.json
fail() { echo "k8s-bridge: $*"; exit 1; }
made() { k8s_made "$ns" "$made_by" "$@"; }

if [ "${1:-}" = "--reset" ]; then
  "$K8S_BIN/kustomize" build infra/k8s/bridge | kc delete --ignore-not-found --wait=true -f - >/dev/null
  kc -n "$ns" delete pvc --all --wait=true >/dev/null
  kc -n "$ns" delete configmap,secret -l "$made_by" --ignore-not-found >/dev/null
  echo "k8s-bridge: removed the bridge, the ledger and kms-dev's keys (.devnet/bridge kept)"
  exit 0
fi

scripts/bridge/bridge-init.sh | sed 's/^/k8s-bridge: /'
go run ./cmd/signer-tls | sed 's/^/k8s-bridge: /'
made secret postgres --from-file=postgres_admin="$b/postgres-admin.txt"
made secret kms-dev --from-file=kms_admin="$b/kms-admin.txt" --from-file=kms_signer="$b/kms-signer.txt" \
  --from-file=kms_rotation="$b/kms-rotation.txt"
made secret deposit-indexer --from-file=indexer_db="$b/indexer.txt"
made secret withdrawal-signer --from-file=signer_db="$b/signer.txt" --from-file=kms_signer="$b/kms-signer.txt" \
  --from-file=ca.pem="$b/tls/ca.pem" --from-file=signer.pem="$b/tls/signer.pem" --from-file=signer-key.pem="$b/tls/signer-key.pem"
made secret withdrawal-payer --from-file=payer_db="$b/payer.txt" \
  --from-file=ca.pem="$b/tls/ca.pem" --from-file=payer.pem="$b/tls/payer.pem" --from-file=payer-key.pem="$b/tls/payer-key.pem"

pins=()
for image in kms-dev deposit-indexer withdrawal-signer withdrawal-payer; do
  digest="$(egress_push_image "$image" -f "infra/images/$image/Dockerfile" .)" || fail "could not build and push $image"
  pins+=("$image=$digest")
  echo "k8s-bridge: built $image, ${digest:0:19}…"
done
rendered="$(k8s_render infra/k8s/bridge "${pins[@]}")" || fail "the bridge's manifests, for the internal registry, do not hold to the rules"
k8s_apply "$rendered"
k8s_rollout "$ns" 300s postgres kms-dev || fail "the ledger or kms-dev is not ready"
# Ready in the cluster is not yet reachable here: the node port follows the pod's
# endpoint a moment later, and until then this machine's connection is reset. Each is
# waited for by what it speaks: PostgreSQL answers an SSLRequest with one byte (S or N),
# kms-dev answers HTTP with a status.
pg_answers() {
  local reply=""
  exec 3<>/dev/tcp/127.0.0.1/15432 || return 1
  printf '\000\000\000\010\004\322\026\057' >&3
  IFS= read -r -t 3 -n 1 reply <&3 || true
  exec 3<&- 3>&-
  [ "$reply" = S ] || [ "$reply" = N ]
}
n=0
until pg_answers 2>/dev/null; do
  n=$((n + 1)); [ "$n" -lt 60 ] || fail "PostgreSQL does not answer on 127.0.0.1:15432"
  sleep 1
done
n=0
until [ "$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:14599/ || true)" != 000 ]; do
  n=$((n + 1)); [ "$n" -lt 60 ] || fail "kms-dev does not answer on 127.0.0.1:14599"
  sleep 1
done

go run ./cmd/ledger-migrate -db 'postgres://admin@127.0.0.1:15432/ledger?sslmode=disable' \
  -db-password-file "$b/postgres-admin.txt" \
  -login "indexer:deposit_indexer:$b/indexer.txt" -login "auditor:ledger_reader:$b/auditor.txt" \
  -login "ops_a:suspense_operator:$b/ops-a.txt" -login "ops_b:suspense_operator:$b/ops-b.txt" \
  -login "payer:withdrawal_payer:$b/payer.txt" -login "requester:withdrawal_requester:$b/requester.txt" \
  -login "signer:withdrawal_signer:$b/signer.txt" | sed 's/^/k8s-bridge: /'
# The vault, once per L2: vault-deploy.sh deploys it and gives the payer its key; on an
# L2 that has it, vault-payer.sh only checks the payer's key and role, or sets them. A
# new L2 holds nothing for the devnet user who pays for the deployment, so 1 ETH is
# deposited from the L1 first (l2-deposit.sh, every wei checked, waited for until safe).
if [ -f "$record" ]; then
  scripts/contracts/vault-payer.sh | sed 's/^/k8s-bridge: /'
else
  scripts/devnet/l2-deposit.sh | sed 's/^/k8s-bridge: /'
  scripts/contracts/vault-deploy.sh | sed 's/^/k8s-bridge: /'
fi
[ -f "$record" ] || fail "no vault deployment record at $record"
made configmap vault-record --from-file=deployment.json="$record"
# Started before the ledger had its logins or the record existed, they would wait in
# back-off: started again now that both are in place.
kc -n "$ns" rollout restart statefulset/deposit-indexer statefulset/withdrawal-signer statefulset/withdrawal-payer >/dev/null
k8s_rollout "$ns" 300s deposit-indexer withdrawal-signer withdrawal-payer || fail "the bridge's services are not ready"
echo "k8s-bridge: ok, $(kc -n "$ns" get pods --no-headers | awk '{print $1 " " $3}' | tr '\n' ';' | sed 's/;$//; s/;/, /g')"
