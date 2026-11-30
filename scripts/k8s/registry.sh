#!/usr/bin/env bash
# Sourced by k8s-up.sh. The cluster pulls Docker Hub's images through a pull-through
# cache, as kind's documentation on local registries sets one up: a registry container,
# settled-registry, on the cluster's Docker network only (no port on this machine),
# keeping what it fetched in the volume settled-registry-cache, which outlives the
# cluster; settled-registry-gar does the same for Google's Artifact Registry, where the
# OP Stack's images are. Each image is fetched from Docker Hub once, with its digest unchanged, and a
# cluster made again pulls it from the cache in seconds. The node's containerd pulls
# Docker Hub's images from the cache only, never from Docker Hub itself
# (/etc/containerd/certs.d/docker.io/hosts.toml), and nothing from any other registry
# (_default/hosts.toml points at a port no one listens on): an image comes into the
# cluster through a cache, or not at all, and a cache that is down fails the pull
# instead of letting the node fetch from the internet. cmd/k8s-lint refuses a manifest
# with an image from a registry no cache fronts (registry_upstreams). The registry
# runs with every capability dropped, a read-only root file system and no new
# privileges, on the settled-egress network as the role registry-cache: it reaches
# Docker Hub only through the egress proxy (scripts/lib/egress.sh), and the cluster's
# nodes reach it on that network.

# shellcheck source=scripts/lib/egress.sh
. "$K8S_ROOT/scripts/lib/egress.sh"

registry_name="settled-registry"
# The registries the cluster may pull from, each through a cache of its own: the cache's
# container, the registry it fetches from, its role on settled-egress and its volume.
# Docker Hub's for the L1's images and every image of Docker Hub; Google's Artifact
# Registry (us-docker.pkg.dev) for the OP Stack's. Comma-separated for cmd/k8s-lint.
registry_upstreams="docker.io,us-docker.pkg.dev,settled-registry-local:5000"
# The registry of the images built here (registry_local_up), named in the manifests
# without a digest, which the script that applies them pins (cmd/k8s-lint -built-here).
registry_local="settled-registry-local:5000"
export registry_upstreams registry_local
registry_caches="docker.io settled-registry https://registry-1.docker.io registry-cache settled-registry-cache
us-docker.pkg.dev settled-registry-gar https://us-docker.pkg.dev registry-cache-gar settled-registry-gar-cache"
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

# registry_local_up: the registry of the images built here, settled-registry-local: no
# upstream and no way out, on settled-egress at an address Docker chooses, where the
# builder pushes to it and the cluster's nodes pull from it, over plain HTTP, as kind's
# local registry is set up. What it holds is in a volume that outlives the cluster.
registry_local_up() {
  local name="${registry_local%%:*}" state
  state="$(docker inspect -f '{{.State.Running}} {{.Config.Image}}' "$name" 2>/dev/null || true)"
  if [ "$state" != "true $registry_image" ]; then
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" --restart unless-stopped --network "$egress_network" \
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
    while read -r registry name upstream role volume; do
      docker exec "$node" mkdir -p "/etc/containerd/certs.d/$registry" || return 1
      docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/$registry/hosts.toml" <<TOML || return 1
# $registry's images from its cache only: the cache is the server, with no fallback.
server = "http://$name:5000"

[host."http://$name:5000"]
  capabilities = ["pull", "resolve"]
TOML
    done <<<"$registry_caches"
    docker exec "$node" mkdir -p "/etc/containerd/certs.d/$registry_local" || return 1
    docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/$registry_local/hosts.toml" <<TOML || return 1
# The images built here, from the cluster's own registry, over plain HTTP.
server = "http://$registry_local"

[host."http://$registry_local"]
  capabilities = ["pull", "resolve"]
TOML
    docker exec "$node" mkdir -p /etc/containerd/certs.d/_default || return 1
    docker exec -i "$node" cp /dev/stdin /etc/containerd/certs.d/_default/hosts.toml <<'TOML' || return 1
# Every other registry: a port no one listens on. No image comes in but through a cache.
server = "http://127.0.0.1:9"

[host."http://127.0.0.1:9"]
  capabilities = ["pull", "resolve"]
TOML
  done
}

# registry_catalog [cache]: the repositories a cache holds, Docker Hub's by default.
registry_catalog() {
  docker exec "${1:-$registry_name}" wget -q -O- http://127.0.0.1:5000/v2/_catalog | jq -r '.repositories[]'
}
