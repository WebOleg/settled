#!/usr/bin/env bash
# Starts observability on the Kubernetes cluster (infra/k8s/observability): makes once
# Grafana's admin password (obs-init.sh), loads infra/observability's configuration
# (Prometheus and its alerts, Alertmanager, Grafana's data source and dashboards) and the
# vault's deployment record as ConfigMaps, builds the vault exporter on the builder and
# pushes it to the cluster's internal registry, applies the manifests with it signed and
# pinned by digest and the others promoted (scripts/lib/supply.sh),
# and waits for every part. A part whose configuration changed is started again, since
# Prometheus and Alertmanager read theirs at start. Run again, it changes nothing that
# is in place. With --reset, deletes observability, its volumes and what it made.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
k8s_tools
ns=settled-obs
made_by="settled/made-by=k8s-obs"
o=infra/observability
record=.devnet/vault/record/deployment.json
fail() { echo "k8s-obs: $*"; exit 1; }
made() { k8s_made "$ns" "$made_by" "$@"; }

if [ "${1:-}" = "--reset" ]; then
  "$K8S_BIN/kustomize" build infra/k8s/observability | kc delete --ignore-not-found --wait=true -f - >/dev/null
  kc -n "$ns" delete pvc --all --wait=true >/dev/null
  kc -n "$ns" delete configmap,secret -l "$made_by" --ignore-not-found >/dev/null
  echo "k8s-obs: removed observability and its volumes"
  exit 0
fi

[ -f "$record" ] || fail "no vault deployment record at $record; make bridge-up"
scripts/observability/obs-init.sh | sed 's/^/k8s-obs: /'
made secret grafana --from-file=grafana_admin=.devnet/observability/grafana-admin.txt
made configmap prometheus --from-file=prometheus.yml="$o/prometheus.yml" --from-file=alerts.yml="$o/alerts.yml"
made configmap alertmanager --from-file=alertmanager.yml="$o/alertmanager.yml"
made configmap grafana-datasources --from-file="$o/grafana/provisioning/datasources"
made configmap grafana-dashboard-providers --from-file="$o/grafana/provisioning/dashboards"
made configmap grafana-dashboards --from-file="$o/grafana/dashboards"
made configmap vault-record --from-file=deployment.json="$record"

digest="$(egress_push_image vault-exporter -f infra/images/vault-exporter/Dockerfile .)" || fail "could not build and push vault-exporter"
echo "k8s-obs: built vault-exporter, ${digest:0:19}…"
rendered="$(k8s_render infra/k8s/observability "vault-exporter=$digest")" || fail "observability's manifests, for the internal registry, do not hold to the rules"
k8s_apply "$rendered"

# Each part's configuration, hashed; a part whose hash differs from the one it last
# started with is started again.
for part in prometheus alertmanager grafana vault-exporter; do
  case "$part" in
    prometheus) files="$o/prometheus.yml $o/alerts.yml" ;;
    alertmanager) files="$o/alertmanager.yml" ;;
    grafana) files="$(find "$o/grafana" -type f | sort | tr '\n' ' ')" ;;
    vault-exporter) files="$record" ;;
  esac
  # shellcheck disable=SC2086
  want="$(cat $files | shasum -a 256 | cut -c1-12)"
  have="$(kc -n "$ns" get statefulset "$part" -o jsonpath='{.spec.template.metadata.annotations.settled/config}' 2>/dev/null || true)"
  if [ "$want" != "$have" ]; then
    kc -n "$ns" patch statefulset "$part" --type merge \
      -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"settled/config\":\"$want\"}}}}}" >/dev/null
  fi
done
k8s_rollout "$ns" 300s prometheus alertmanager grafana vault-exporter || fail "observability is not ready"
echo "k8s-obs: ok, $(kc -n "$ns" get pods --no-headers | awk '{print $1 " " $3}' | tr '\n' ';' | sed 's/;$//; s/;/, /g')"
