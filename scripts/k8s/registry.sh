#!/usr/bin/env bash
# Sourced by k8s-up.sh. The cluster pulls Docker Hub's images through a pull-through
# cache, as kind's documentation on local registries sets one up: a registry container,
# settled-registry, on the cluster's Docker network only (no port on this machine),
# keeping what it fetched in the volume settled-registry-cache, which outlives the
# cluster. Each image is fetched from Docker Hub once, with its digest unchanged, and a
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
# The registries the cluster may pull from, each through a cache of its own.
registry_upstreams="docker.io"
export registry_upstreams
registry_image="registry:3.1.2@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c"

registry_up() {
  local state addr
  egress_up || return 1
  egress_opts registry-cache || return 1
  addr="$(awk '$2 == "registry-cache" { print $1; exit }' "$egress_root/infra/egress/roles")"
  state="$(docker inspect -f "{{.State.Running}} {{.Config.Image}} {{(index .NetworkSettings.Networks \"$egress_network\").IPAddress}}" "$registry_name" 2>/dev/null || true)"
  if [ "$state" != "true $registry_image $addr" ]; then
    docker rm -f "$registry_name" >/dev/null 2>&1 || true
    docker run -d --name "$registry_name" --restart unless-stopped "${EGRESS_OPTS[@]}" \
      --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
      -e REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io \
      -e REGISTRY_STORAGE_DELETE_ENABLED=false \
      -v settled-registry-cache:/var/lib/registry \
      "$registry_image" >/dev/null || return 1
  fi
  local node
  for node in $("$K8S_BIN/kind" get nodes --name "$K8S_CLUSTER"); do
    docker inspect -f '{{json .NetworkSettings.Networks}}' "$node" | jq -e --arg n "$egress_network" 'has($n)' >/dev/null \
      || docker network connect "$egress_network" "$node" || return 1
    docker exec "$node" mkdir -p /etc/containerd/certs.d/docker.io /etc/containerd/certs.d/_default
    docker exec -i "$node" cp /dev/stdin /etc/containerd/certs.d/docker.io/hosts.toml <<TOML
# Docker Hub's images from the cache only: the cache is the server, with no fallback.
server = "http://$registry_name:5000"

[host."http://$registry_name:5000"]
  capabilities = ["pull", "resolve"]
TOML
    docker exec -i "$node" cp /dev/stdin /etc/containerd/certs.d/_default/hosts.toml <<'TOML'
# Every other registry: a port no one listens on. No image comes in but through a cache.
server = "http://127.0.0.1:9"

[host."http://127.0.0.1:9"]
  capabilities = ["pull", "resolve"]
TOML
  done
}

# registry_catalog lists the repositories the cache holds.
registry_catalog() {
  docker exec "$registry_name" wget -q -O- http://127.0.0.1:5000/v2/_catalog | jq -r '.repositories[]'
}
