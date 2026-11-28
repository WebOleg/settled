#!/usr/bin/env bash
# Sourced by k8s-up.sh. The cluster pulls Docker Hub's images through a pull-through
# cache, as kind's documentation on local registries sets one up: a registry container,
# settled-registry, on the cluster's Docker network only (no port on this machine),
# keeping what it fetched in the volume settled-registry-cache, which outlives the
# cluster. Each image is fetched from Docker Hub once, with its digest unchanged, and a
# cluster made again pulls it from the cache in seconds. The node's containerd is told
# to ask the cache first and Docker Hub itself if the cache does not answer
# (/etc/containerd/certs.d/docker.io/hosts.toml). The registry runs with every
# capability dropped, a read-only root file system and no new privileges.

registry_name="settled-registry"
registry_image="registry:3.0.0@sha256:6c5666b861f3505b116bb9aa9b25175e71210414bd010d92035ff64018f9457e"

registry_up() {
  local state
  state="$(docker inspect -f '{{.State.Running}} {{.Config.Image}}' "$registry_name" 2>/dev/null || true)"
  if [ "$state" != "true $registry_image" ]; then
    docker rm -f "$registry_name" >/dev/null 2>&1 || true
    docker run -d --name "$registry_name" --restart unless-stopped --network kind \
      --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
      -e REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io \
      -e REGISTRY_STORAGE_DELETE_ENABLED=false \
      -v settled-registry-cache:/var/lib/registry \
      "$registry_image" >/dev/null
  fi
  local node
  for node in $("$K8S_BIN/kind" get nodes --name "$K8S_CLUSTER"); do
    docker exec "$node" mkdir -p /etc/containerd/certs.d/docker.io
    docker exec -i "$node" cp /dev/stdin /etc/containerd/certs.d/docker.io/hosts.toml <<TOML
server = "https://registry-1.docker.io"

[host."http://$registry_name:5000"]
  capabilities = ["pull", "resolve"]
TOML
  done
}

# registry_catalog lists the repositories the cache holds.
registry_catalog() {
  docker exec "$registry_name" wget -q -O- http://127.0.0.1:5000/v2/_catalog | jq -r '.repositories[]'
}
