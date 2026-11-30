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
# Docker gives an address of its own choosing (a cluster node's) only from the upper
# half; the lower half is the proxy's, the internal registry's and the roles', which are
# always given.
egress_dynamic="10.250.0.128/25"
egress_proxy="http://$egress_ip:4750"
egress_root="$(git rev-parse --show-toplevel)"
export egress_network egress_proxy
# BuildKit's rootless image, in a container of its own on settled-egress at the builder
# role's address; buildx reaches it through docker exec.
egress_builder="settled-builder"
egress_buildkitd="settled-buildkitd"
# The cluster's internal registry (scripts/k8s/registry.sh), on settled-egress at an
# address of its own outside the roles': it never goes out. It is named by its address,
# since containerd, cosign and policy-controller speak plain HTTP to a private address
# and HTTPS to a name.
egress_local_ip="10.250.0.3"
egress_local_registry="$egress_local_ip:5000"
buildkit_image="docker.io/moby/buildkit:v0.35.1-rootless@sha256:7d02292556e66feea6d2d89b7ec143503b57e4f59a4efc6b7ece8547e4d3e5be"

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

# egress_network_up: the closed network, made again if it differs; the containers on it
# keep their addresses across that.
egress_network_up() {
  local want state members m name ip
  want="true $egress_subnet $egress_dynamic"
  state="$(docker network inspect -f '{{.Internal}} {{range .IPAM.Config}}{{.Subnet}} {{.IPRange}}{{end}}' "$egress_network" 2>/dev/null || true)"
  [ "$state" = "$want" ] && return 0
  members=""
  if [ -n "$state" ]; then
    members="$(docker network inspect -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}' "$egress_network")" || return 1
    while read -r name ip; do
      [ -n "$name" ] || continue
      docker network disconnect -f "$egress_network" "$name" >/dev/null || return 1
    done <<<"$members"
    docker network rm "$egress_network" >/dev/null || { echo "egress: could not remove $egress_network ($state)" >&2; return 1; }
  fi
  docker network create --internal --subnet "$egress_subnet" --ip-range "$egress_dynamic" "$egress_network" >/dev/null || return 1
  while read -r name ip; do
    [ -n "$name" ] || continue
    ip="${ip%/*}"
    m="$(awk -v a="$ip" '$1 == a { print $2; exit }' "$egress_root/infra/egress/roles")"
    if [ -n "$m" ] || [ "$ip" = "$egress_ip" ] || [ "$ip" = "$egress_local_ip" ]; then
      docker network connect --ip "$ip" "$egress_network" "$name" || return 1
    else
      docker network connect "$egress_network" "$name" || return 1
    fi
  done <<<"$members"
}

egress_up() {
  local tag want state n
  egress_build || { echo "egress: could not build the proxy's image" >&2; return 1; }
  tag="$(egress_tag)" || return 1
  egress_network_up || return 1
  want="$tag $(cat "$egress_root/infra/egress/config.yaml" "$egress_root/infra/egress/acl.yaml" "$egress_root/infra/egress/roles" | shasum -a 256 | cut -c1-12)"
  state="$(docker inspect -f '{{.State.Running}} {{index .Config.Labels "settled.egress"}}' "$egress_name" 2>/dev/null || true)"
  if [ "$state" != "true $want" ]; then
    docker rm -f "$egress_name" >/dev/null 2>&1 || true
    docker run -d --name "$egress_name" --restart unless-stopped --label "settled.egress=$want" \
      --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
      -v "$egress_root/infra/egress:/config:ro" "$tag" --config-file /config/config.yaml >/dev/null || return 1
    docker network connect --ip "$egress_ip" "$egress_network" "$egress_name" || return 1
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

# egress_builder_up: the builder, made again when its image, address or AppArmor profile
# changes. It runs as an unprivileged user (uid 1000) with no effective capability, in a
# user namespace of its own with no process sandbox, and with NET_ADMIN and NET_RAW
# dropped: it cannot change its address to take another role's. Docker's default
# seccomp profile refuses the user namespace rootless BuildKit makes, so it is off.
# Where Docker uses AppArmor, the builder runs under infra/egress/buildkitd.apparmor
# (Docker's default profile with that user namespace and its mounts allowed), which must
# be loaded first; the masked system paths stay as Docker sets them. buildx reaches it
# through docker exec (the remote driver), with no port; the proxy is in its environment
# for the base images it pulls, and egress_build_image passes it to each RUN step. Its
# configuration (infra/egress/buildkitd.toml) names the cluster's internal registry,
# which it reaches directly on the closed network (NO_PROXY).
egress_builder_up() {
  local addr state holder n apparmor="" profile=() config
  egress_up || return 1
  if docker info -f '{{json .SecurityOptions}}' | grep -q '"name=apparmor"'; then
    apparmor="settled-buildkitd"
    profile=(--security-opt "apparmor=$apparmor")
  fi
  addr="$(awk '$2 == "builder" { print $1; exit }' "$egress_root/infra/egress/roles")"
  [ -n "$addr" ] || { echo "egress: no address for role builder in infra/egress/roles" >&2; return 1; }
  # A builder of another driver (the privileged one buildx made) goes first: its
  # container holds the builder's address on the network.
  if docker buildx inspect "$egress_builder" >/dev/null 2>&1 \
    && [ "$(docker buildx inspect "$egress_builder" | awk '$1 == "Driver:" { print $2; exit }')" != remote ]; then
    docker buildx rm -f "$egress_builder" >/dev/null || { echo "egress: could not remove the builder $egress_builder" >&2; return 1; }
  fi
  config="$(shasum -a 256 <"$egress_root/infra/egress/buildkitd.toml" | cut -c1-12)"
  state="$(docker inspect -f "{{.State.Running}} {{.Config.Image}} {{with index .NetworkSettings.Networks \"$egress_network\"}}{{.IPAddress}}{{end}} {{index .Config.Labels \"settled.buildkitd\"}} {{.AppArmorProfile}}" "$egress_buildkitd" 2>/dev/null || true)"
  if [ "$state" != "true $buildkit_image $addr $config $apparmor" ]; then
    docker rm -f "$egress_buildkitd" >/dev/null 2>&1 || true
    # Any other container at the builder's address would take its role: it stops here.
    holder="$(docker network inspect -f "{{range \$id, \$c := .Containers}}{{if eq \$c.IPv4Address \"$addr/24\"}}{{\$c.Name}}{{end}}{{end}}" "$egress_network")" || return 1
    [ -z "$holder" ] || { echo "egress: $holder holds the builder's address $addr on $egress_network" >&2; return 1; }
    docker run -d --name "$egress_buildkitd" --restart unless-stopped --network "$egress_network" --ip "$addr" \
      --label "settled.buildkitd=$config" \
      --security-opt seccomp=unconfined ${profile[@]+"${profile[@]}"} --cap-drop NET_ADMIN --cap-drop NET_RAW \
      -e "HTTPS_PROXY=$egress_proxy" -e "HTTP_PROXY=$egress_proxy" -e "https_proxy=$egress_proxy" -e "http_proxy=$egress_proxy" \
      -e "NO_PROXY=$egress_local_ip" -e "no_proxy=$egress_local_ip" \
      -v "$egress_root/infra/egress/buildkitd.toml:/home/user/.config/buildkit/buildkitd.toml:ro" \
      "$buildkit_image" --oci-worker-no-process-sandbox >/dev/null || {
      echo "egress: the builder did not start" >&2
      [ -z "$apparmor" ] || echo "egress: its AppArmor profile is loaded with: sudo apparmor_parser -r -W infra/egress/buildkitd.apparmor" >&2
      return 1
    }
  fi
  n=0
  until docker exec "$egress_buildkitd" buildctl debug workers >/dev/null 2>&1; do
    sleep 2
    n=$((n + 2))
    if [ "$n" -ge 90 ] || [ "$(docker inspect -f '{{.State.Running}}' "$egress_buildkitd" 2>/dev/null)" != true ]; then
      echo "egress: the builder did not answer:" >&2
      docker logs "$egress_buildkitd" 2>&1 | tail -5 >&2
      return 1
    fi
  done
  if ! docker buildx inspect "$egress_builder" >/dev/null 2>&1; then
    docker buildx create --name "$egress_builder" --driver remote "docker-container://$egress_buildkitd" >/dev/null \
      || { echo "egress: could not create the builder $egress_builder" >&2; return 1; }
  fi
}

# egress_build_image <docker buildx build arguments...>: builds an image on the builder
# and loads it into Docker. Every RUN step goes out only through the proxy, as the role
# builder; an image built elsewhere could not reach the proxy's address. Each step is
# checked here: a caller may run this under || or if, where set -e does not stop it.
egress_build_image() {
  egress_builder_up || return 1
  docker buildx build --builder "$egress_builder" --load -q \
    --build-arg "HTTPS_PROXY=$egress_proxy" --build-arg "HTTP_PROXY=$egress_proxy" \
    --build-arg "https_proxy=$egress_proxy" --build-arg "http_proxy=$egress_proxy" "$@"
}

# egress_push_image <name> <docker buildx build arguments...>: builds an image on the
# builder and pushes it to the cluster's internal registry as 10.250.0.3:5000/<name>,
# with BuildKit's SBOM of it (SPDX, from its scanner image) and the SLSA provenance of
# its build (mode=max) in an attestation manifest beside it; prints the digest of the
# image index it was pushed with, which scripts/lib/supply.sh reads, signs and pins.
# RUN steps go out as in egress_build_image. Every time in the image is the last
# commit's (SOURCE_DATE_EPOCH, rewrite-timestamp), so the same source builds the same
# image digest and a run that changes nothing restarts nothing; the index differs from
# build to build, since the provenance records when each ran.
egress_push_image() {
  local name="$1" meta digest epoch
  shift
  egress_builder_up || return 1
  epoch="$(git -C "$egress_root" log -1 --format=%ct)" || return 1
  meta="$(mktemp)"
  docker buildx build --builder "$egress_builder" -q --metadata-file "$meta" \
    --build-arg "SOURCE_DATE_EPOCH=$epoch" --sbom=true --provenance=mode=max \
    --output "type=image,name=$egress_local_registry/$name:latest,push=true,rewrite-timestamp=true" \
    --build-arg "HTTPS_PROXY=$egress_proxy" --build-arg "HTTP_PROXY=$egress_proxy" \
    --build-arg "https_proxy=$egress_proxy" --build-arg "http_proxy=$egress_proxy" "$@" >/dev/null || { rm -f "$meta"; return 1; }
  digest="$(jq -r '."containerimage.digest" // empty' "$meta")"
  rm -f "$meta"
  case "$digest" in sha256:????????????????????????????????????????????????????????????????) echo "$digest" ;; *) echo "egress: no digest for $name" >&2; return 1 ;; esac
}

# egress_report <since>: the proxy's decisions since a time (RFC 3339), one line each:
# role, host and "allowed" or "refused: <reason>", tab-separated.
egress_report() {
  docker logs --since "$1" "$egress_name" 2>&1 \
    | jq -Rr 'fromjson? | select(.msg == "CANONICAL-PROXY-DECISION")
        | "\(if (.role // "") == "" then "no-role" else .role end)\t\(.requested_host | sub(":[0-9]+$"; ""))\t\(if .allow then "allowed" else "refused: \(.decision_reason)" end)"'
}
