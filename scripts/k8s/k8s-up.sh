#!/usr/bin/env bash
# Starts the devnet's local Kubernetes cluster (infra/k8s/kind.yaml) if it is not there,
# checks it runs the pinned node image and Kubernetes version, starts the internal
# registry it pulls every image from and the caches images are promoted from
# (registry.sh), closes the node to the internet (node-egress.sh), applies what every
# namespace starts with (infra/k8s/base), and starts admission, which lets only signed
# images in (k8s-admission.sh). Run again, it changes nothing that is in place.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/k8s/registry.sh
. scripts/k8s/registry.sh
# shellcheck source=scripts/k8s/node-egress.sh
. scripts/k8s/node-egress.sh
k8s_tools

image="$(sed -n 's/^ *image: *\(kindest\/node:[^ ]*@sha256:[0-9a-f]\{64\}\) *$/\1/p' infra/k8s/kind.yaml)"
[ -n "$image" ] || { echo "k8s-up: no pinned node image in infra/k8s/kind.yaml"; exit 1; }
clusters="$("$K8S_BIN/kind" get clusters 2>/dev/null)"
if grep -qx "$K8S_CLUSTER" <<<"$clusters"; then
  echo "k8s-up: cluster $K8S_CLUSTER is there"
  # Stopped by make down: started again, with its volumes, and waited for.
  if [ "$(docker inspect -f '{{.State.Running}}' "$K8S_CLUSTER-control-plane")" != true ]; then
    docker start "$K8S_CLUSTER-control-plane" >/dev/null
    n=0
    until kc get --raw /readyz >/dev/null 2>&1; do
      n=$((n + 2)); [ "$n" -lt 180 ] || { echo "k8s-up: the API server did not come back"; exit 1; }
      sleep 2
    done
    echo "k8s-up: the node is started again"
  fi
else
  config="$(mktemp)"
  trap 'rm -f "$config"' EXIT
  sed "s#@REPO@#$K8S_ROOT#" infra/k8s/kind.yaml > "$config"
  "$K8S_BIN/kind" create cluster --config "$config" --wait 180s
fi
# The node runs the image the file pins, and the API server the version it holds.
node="$(docker inspect --format '{{.Config.Image}}' "$K8S_CLUSTER-control-plane")"
[ "$node" = "$image" ] || { echo "k8s-up: the node runs $node, not $image; make k8s-down and make k8s-up"; exit 1; }
# The node publishes the ports the file maps, and no other: a cluster made from an older
# file has to be made again (make k8s-down), since kind cannot add a port to a node.
want="$(sed -n 's/.*containerPort: \([0-9]*\), hostPort: \([0-9]*\), listenAddress: \([0-9.]*\).*/\1\/tcp -> \3:\2/p' infra/k8s/kind.yaml | sort)"
have="$(docker port "$K8S_CLUSTER-control-plane" | grep -v '^6443/' | sort || true)"
[ "$want" = "$have" ] || { echo "k8s-up: the node publishes"; echo "${have:-nothing}"; echo "want"; echo "$want"; echo "make k8s-down and make k8s-up, which deletes what the cluster holds"; exit 1; }
server="$(kc version -o json | jq -r '.serverVersion.gitVersion')"
[ "$server" = "v$K8S_VERSION" ] || { echo "k8s-up: the API server is $server, not v$K8S_VERSION"; exit 1; }
registry_up
node_egress_close
"$K8S_BIN/kustomize" build infra/k8s/base | kc apply -f - >/dev/null
scripts/k8s/k8s-admission.sh
echo "k8s-up: ok, Kubernetes $server on $(kc get nodes --no-headers | wc -l | tr -d ' ') node; namespaces: $(kc get ns -l pod-security.kubernetes.io/enforce=restricted -o name | sed 's#namespace/##' | tr '\n' ' ')"
