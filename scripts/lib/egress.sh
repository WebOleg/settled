#!/usr/bin/env bash
# Sourced by the scripts whose containers go out to the internet: Trivy
# (scripts/check-vuln.sh), the cluster's registry cache (scripts/k8s/registry.sh) and
# the builder of every image built here (egress_build_image).
# Such a container sits on settled-egress, a Docker network with no way out (--internal,
# 10.250.0.0/24), at the address of its role (infra/egress/roles), and reaches the
# internet only through the egress proxy at 10.250.0.2, the one container on both that
# network and Docker's default one. The proxy (cmd/egress-proxy, Stripe's Smokescreen)
# names each client by its address, lets each role through only to the hosts
# infra/egress/acl.yaml lists for it, refuses a client with no role, and logs every
# connection (docs/design/egress.md). Its image is built here, and the proxy made again
# when its program or its configuration changes.

egress_network="settled-egress"
egress_subnet="10.250.0.0/24"
egress_name="settled-egress"
egress_ip="10.250.0.2"
egress_proxy="http://$egress_ip:4750"
egress_root="$(git rev-parse --show-toplevel)"
export egress_network egress_proxy
# BuildKit, in a container of its own on settled-egress at the builder role's address.
egress_builder="settled-builder"
buildkit_image="docker.io/moby/buildkit:v0.35.1@sha256:baf6138eb8c37644800c7c913fba051e840ebb9ba13eaf92d92ef9a1712d0b4c"

# egress_tag: the proxy's image tag, from everything it is built from and this
# machine's platform.
egress_tag() {
  local h
  h="$( (cd "$egress_root" && cat go.mod go.sum cmd/egress-proxy/*.go internal/egressrole/*.go infra/images/egress-proxy/Dockerfile \
    && go env GOVERSION && docker version -f '{{.Server.Arch}}') | shasum -a 256 | cut -c1-12)"
  echo "settled-egress-proxy:$h"
}

# egress_build: builds the proxy's image unless it is here. The program is built on this
# machine with the Go the repository pins; the image only copies it in.
egress_build() {
  local tag ctx
  tag="$(egress_tag)"
  docker image inspect "$tag" >/dev/null 2>&1 && return 0
  ctx="$(mktemp -d)"
  cp "$egress_root/infra/images/egress-proxy/Dockerfile" "$ctx/"
  (cd "$egress_root" && CGO_ENABLED=0 GOOS=linux GOARCH="$(docker version -f '{{.Server.Arch}}')" GOTOOLCHAIN=local \
    go build -trimpath -ldflags=-s -o "$ctx/egress-proxy" ./cmd/egress-proxy) || { rm -rf "$ctx"; return 1; }
  docker build -q -t "$tag" "$ctx" >/dev/null || { rm -rf "$ctx"; return 1; }
  rm -rf "$ctx"
}

egress_up() {
  local tag want state n
  egress_build
  tag="$(egress_tag)"
  state="$(docker network inspect -f '{{.Internal}} {{range .IPAM.Config}}{{.Subnet}}{{end}}' "$egress_network" 2>/dev/null || true)"
  if [ "$state" != "true $egress_subnet" ]; then
    if [ -n "$state" ]; then
      docker network rm "$egress_network" >/dev/null || { echo "egress: $egress_network exists as '$state' and is in use" >&2; return 1; }
    fi
    docker network create --internal --subnet "$egress_subnet" "$egress_network" >/dev/null
  fi
  want="$tag $(cat "$egress_root/infra/egress/config.yaml" "$egress_root/infra/egress/acl.yaml" "$egress_root/infra/egress/roles" | shasum -a 256 | cut -c1-12)"
  state="$(docker inspect -f '{{.State.Running}} {{index .Config.Labels "settled.egress"}}' "$egress_name" 2>/dev/null || true)"
  if [ "$state" != "true $want" ]; then
    docker rm -f "$egress_name" >/dev/null 2>&1 || true
    docker run -d --name "$egress_name" --restart unless-stopped --label "settled.egress=$want" \
      --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
      -v "$egress_root/infra/egress:/config:ro" "$tag" --config-file /config/config.yaml >/dev/null
    docker network connect --ip "$egress_ip" "$egress_network" "$egress_name"
  fi
  # The log is read whole, then searched: with pipefail, grep -q ending first would fail
  # the pipe on a long log.
  local log
  n=0
  while :; do
    log="$(docker logs "$egress_name" 2>&1 || true)"
    case "$log" in *'"msg":"Self-connection detection initialized"'*) break ;; esac
    n=$((n + 1))
    if [ "$n" -ge 30 ]; then
      echo "egress: the proxy did not start:" >&2
      printf '%s\n' "$log" | tail -5 >&2
      return 1
    fi
    sleep 1
  done
}

# egress_opts <role>: sets EGRESS_OPTS to the docker run options that put a container on
# the closed network at its role's address, with the proxy as its way out.
egress_opts() {
  local addr
  addr="$(awk -v r="$1" '$2 == r { print $1; exit }' "$egress_root/infra/egress/roles")"
  [ -n "$addr" ] || { echo "egress: no address for role $1 in infra/egress/roles" >&2; return 1; }
  # shellcheck disable=SC2034 # read by the scripts that source this file
  EGRESS_OPTS=(--network "$egress_network" --ip "$addr"
    -e "HTTPS_PROXY=$egress_proxy" -e "HTTP_PROXY=$egress_proxy"
    -e "https_proxy=$egress_proxy" -e "http_proxy=$egress_proxy")
}

# egress_builder_up: the builder, made again when its image changes, at the builder
# role's address. buildx starts it with the proxy in its environment for the base
# images it pulls; egress_build_image passes the proxy to each RUN step.
egress_builder_up() {
  local c addr ip
  egress_up
  c="buildx_buildkit_${egress_builder}0"
  addr="$(awk '$2 == "builder" { print $1; exit }' "$egress_root/infra/egress/roles")"
  if [ "$(docker inspect -f '{{.Config.Image}}' "$c" 2>/dev/null || true)" != "$buildkit_image" ]; then
    docker buildx rm -f "$egress_builder" >/dev/null 2>&1 || true
    docker buildx create --name "$egress_builder" --driver docker-container \
      --driver-opt "image=$buildkit_image" --driver-opt "network=$egress_network" \
      --driver-opt "env.HTTPS_PROXY=$egress_proxy" --driver-opt "env.HTTP_PROXY=$egress_proxy" \
      --driver-opt "env.https_proxy=$egress_proxy" --driver-opt "env.http_proxy=$egress_proxy" >/dev/null
  fi
  docker buildx inspect --bootstrap "$egress_builder" >/dev/null
  ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$egress_network\").IPAddress}}" "$c" 2>/dev/null || true)"
  if [ "$ip" != "$addr" ]; then
    docker network disconnect "$egress_network" "$c" >/dev/null 2>&1 || true
    docker network connect --ip "$addr" "$egress_network" "$c"
  fi
}

# egress_build_image <docker buildx build arguments...>: builds an image on the builder
# and loads it into Docker. Every RUN step goes out only through the proxy, as the role
# builder; an image built elsewhere could not reach the proxy's address.
egress_build_image() {
  egress_builder_up
  docker buildx build --builder "$egress_builder" --load -q \
    --build-arg "HTTPS_PROXY=$egress_proxy" --build-arg "HTTP_PROXY=$egress_proxy" \
    --build-arg "https_proxy=$egress_proxy" --build-arg "http_proxy=$egress_proxy" "$@"
}

# egress_report <since>: the proxy's decisions since a time (RFC 3339), one line each:
# role, host and "allowed" or "refused: <reason>", tab-separated.
egress_report() {
  docker logs --since "$1" "$egress_name" 2>&1 \
    | jq -Rr 'fromjson? | select(.msg == "CANONICAL-PROXY-DECISION")
        | "\(if (.role // "") == "" then "no-role" else .role end)\t\(.requested_host | sub(":[0-9]+$"; ""))\t\(if .allow then "allowed" else "refused: \(.decision_reason)" end)"'
}
