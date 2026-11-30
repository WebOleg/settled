#!/usr/bin/env bash
# Sourced by the Kubernetes scripts. The cluster's node pulls every image from one
# registry, the internal one: settled-registry-local, a registry container on
# settled-egress at 10.250.0.3:5000, with no way out, keeping what it holds in the
# volume settled-registry-local-data, which outlives the cluster. The builder pushes the
# images built here to it; every other image the cluster runs is promoted into it
# (scripts/lib/supply.sh) from a pull-through cache, as kind's documentation on local
# registries sets one up: settled-registry for Docker Hub, settled-registry-gar for
# Google's Artifact Registry (the OP Stack's images), settled-registry-ghcr for GitHub's
# (policy-controller), each on settled-egress as a role of its own that reaches only its
# registry, through the egress proxy (scripts/lib/egress.sh), and keeping what it
# fetched in a volume of its own. Every registry runs with every capability dropped, a
# read-only root file system and no new privileges. The node's containerd pulls from the
# internal registry only (/etc/containerd/certs.d/10.250.0.3:5000/hosts.toml), and from
# no other (_default/hosts.toml points at a port no one listens on): an image the cluster
# runs has been built here or promoted, and signed (infra/k8s/admission), or the node
# cannot pull it. cmd/k8s-lint refuses a manifest with an image from a registry no cache
# fronts (registry_upstreams), and a rendered one with an image from anywhere but the
# internal registry.

# shellcheck source=scripts/lib/egress.sh
. "$K8S_ROOT/scripts/lib/egress.sh"

registry_name="settled-registry"
# The internal registry (registry_local_up). The images built here are named in the
# manifests by it, without a digest, which the script that applies them pins
# (cmd/k8s-lint -built-here).
registry_local="$egress_local_registry"
# The registries the manifests may name, each fronted by a cache of its own, and the
# internal one. Comma-separated for cmd/k8s-lint.
registry_upstreams="docker.io,us-docker.pkg.dev,ghcr.io,$registry_local"
export registry_upstreams registry_local
# Each cache: the registry it fronts, its container, the registry it fetches from, its
# role on settled-egress and its volume.
registry_caches="docker.io settled-registry https://registry-1.docker.io registry-cache settled-registry-cache
us-docker.pkg.dev settled-registry-gar https://us-docker.pkg.dev registry-cache-gar settled-registry-gar-cache
ghcr.io settled-registry-ghcr https://ghcr.io registry-cache-ghcr settled-registry-ghcr-cache"
registry_image="registry:3.1.2@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c"

# registry_cache_up <name> <upstream> <role> <volume>: one cache, made again when its
# image or address changes.
registry_cache_up() {
  local name="$1" upstream="$2" role="$3" volume="$4" state addr
  egress_opts "$role" || return 1
  addr="$(awk -v r="$role" '$2 == r { print $1; exit }' "$egress_root/infra/egress/roles")"
  state="$(docker inspect -f "{{.State.Running}} {{.Config.Image}} {{with index .NetworkSettings.Networks \"$egress_network\"}}{{.IPAddress}}{{end}}" "$name" 2>/dev/null || true)"
  if [ "$state" != "true $registry_image $addr" ]; then
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" --restart unless-stopped "${EGRESS_OPTS[@]}" \
      --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
      -e "REGISTRY_PROXY_REMOTEURL=$upstream" \
      -e REGISTRY_STORAGE_DELETE_ENABLED=false \
      -v "$volume:/var/lib/registry" \
      "$registry_image" >/dev/null || return 1
  fi
}

# registry_local_up: the internal registry, settled-registry-local: no upstream and no
# way out, on settled-egress at 10.250.0.3, where the builder pushes to it, the
# promotion copies into it and the cluster's node pulls from it, over plain HTTP, as
# kind's local registry is set up. Made again when its image or address changes.
registry_local_up() {
  local name="settled-registry-local" state holder
  state="$(docker inspect -f "{{.State.Running}} {{.Config.Image}} {{with index .NetworkSettings.Networks \"$egress_network\"}}{{.IPAddress}}{{end}}" "$name" 2>/dev/null || true)"
  if [ "$state" != "true $registry_image $egress_local_ip" ]; then
    docker rm -f "$name" >/dev/null 2>&1 || true
    holder="$(docker network inspect -f "{{range \$id, \$c := .Containers}}{{if eq \$c.IPv4Address \"$egress_local_ip/24\"}}{{\$c.Name}}{{end}}{{end}}" "$egress_network")" || return 1
    [ -z "$holder" ] || { echo "registry: $holder holds the internal registry's address $egress_local_ip" >&2; return 1; }
    docker run -d --name "$name" --restart unless-stopped --network "$egress_network" --ip "$egress_local_ip" \
      --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
      -e REGISTRY_STORAGE_DELETE_ENABLED=false \
      -v settled-registry-local-data:/var/lib/registry \
      "$registry_image" >/dev/null || return 1
  fi
}

registry_up() {
  local registry name upstream role volume node
  egress_up || return 1
  registry_local_up || return 1
  while read -r registry name upstream role volume; do
    registry_cache_up "$name" "$upstream" "$role" "$volume" || return 1
  done <<<"$registry_caches"
  for node in $("$K8S_BIN/kind" get nodes --name "$K8S_CLUSTER"); do
    docker inspect -f '{{json .NetworkSettings.Networks}}' "$node" | jq -e --arg n "$egress_network" 'has($n)' >/dev/null \
      || docker network connect "$egress_network" "$node" || return 1
    # The caches are the promotion's, not the node's: a hosts.toml an older version of
    # this script wrote for one goes.
    while read -r registry name upstream role volume; do
      docker exec "$node" rm -rf "/etc/containerd/certs.d/$registry" || return 1
    done <<<"$registry_caches"
    docker exec "$node" rm -rf /etc/containerd/certs.d/settled-registry-local:5000 || return 1
    docker exec "$node" mkdir -p "/etc/containerd/certs.d/$registry_local" || return 1
    docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/$registry_local/hosts.toml" <<TOML || return 1
# Every image the cluster runs, from the internal registry, over plain HTTP.
server = "http://$registry_local"

[host."http://$registry_local"]
  capabilities = ["pull", "resolve"]
TOML
    docker exec "$node" mkdir -p /etc/containerd/certs.d/_default || return 1
    docker exec -i "$node" cp /dev/stdin /etc/containerd/certs.d/_default/hosts.toml <<'TOML' || return 1
# Every other registry: a port no one listens on. No image comes in but from the
# internal registry.
server = "http://127.0.0.1:9"

[host."http://127.0.0.1:9"]
  capabilities = ["pull", "resolve"]
TOML
  done
}

# registry_catalog [registry]: the repositories a registry holds, Docker Hub's cache by
# default. A cache has the egress proxy in its environment, which is not for this.
registry_catalog() {
  docker exec -e http_proxy= -e HTTP_PROXY= "${1:-$registry_name}" wget -q -O- http://127.0.0.1:5000/v2/_catalog | jq -r '.repositories[]'
}
