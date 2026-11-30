#!/usr/bin/env bash
# Sourced by the Kubernetes scripts that apply workloads, after scripts/lib/k8s.sh. Every
# image the cluster runs comes from its internal registry, 10.250.0.3:5000
# (scripts/k8s/registry.sh), signed by the devnet's key; policy-controller admits
# nothing else (infra/k8s/admission). The key is a cosign key pair made once on each
# machine in .devnet/signing (mode 600, its password in a file beside it, never on a
# command line), and signs in cosign's classic format with no transparency log: it
# never leaves the machine. cosign, built for Linux from tools/go.mod, runs in the
# pinned distroless image on settled-egress, as this machine's user, with no capability,
# a read-only root and no way out: it reaches the registries on that network only.
# - An image built here (supply_built): BuildKit pushed it with its SBOM (SPDX) and the
#   SLSA provenance of its build in an attestation manifest (egress_push_image). Both
#   are read out of it, and the image itself (linux/<arch>) is signed and given both as
#   attestations, by the key; the manifests pin that image's digest.
# - A third-party image (supply_promote): its maker's signature or provenance is shown
#   first (scripts/lib/makers.sh), then its linux/<arch> image is copied by digest from
#   the pull-through cache of its registry into 10.250.0.3:5000/<registry>/<path>, with
#   any signature its maker attached there, and signed, with an attestation of its
#   promotion that names the reference and digest it was copied from.
# Each is done once per image and key: .devnet/signing/signed lists what this key
# signed, and an image is done again if the registry lost its signature.

# shellcheck source=scripts/k8s/registry.sh
. "$K8S_ROOT/scripts/k8s/registry.sh"
# shellcheck source=scripts/lib/makers.sh
. "$K8S_ROOT/scripts/lib/makers.sh"

supply_dir="$K8S_ROOT/.devnet/signing"
supply_work="$K8S_ROOT/.devnet/supply"
supply_base="gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab"
supply_local="settled-registry-local"
supply_spdx="https://spdx.dev/Document"
supply_slsa="https://slsa.dev/provenance/v1"
supply_promotion="https://github.com/WebOleg/settled/promotion/v1"
supply_index="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json"
supply_manifest="application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
supply_sign=(--key /k/cosign.key --use-signing-config=false --tlog-upload=false --new-bundle-format=false --yes)
SUPPLY_COSIGN=""
SUPPLY_ARCH=""

# supply_up: cosign for Linux and for this machine (makers.sh), and the key, made if it
# is not there. Once per shell: a caller that runs supply_built or supply_promote in a
# subshell, $(...), calls it first, or each subshell builds cosign again and the
# caller's own supply_cosign has none.
supply_up() {
  [ -z "$SUPPLY_COSIGN" ] || return 0
  SUPPLY_ARCH="$(docker version -f '{{.Server.Arch}}')" || return 1
  mkdir -p "$TOOLS_BIN/linux-$SUPPLY_ARCH" || return 1
  GOOS=linux GOARCH="$SUPPLY_ARCH" CGO_ENABLED=0 GOTOOLCHAIN=local \
    go build -C "$TOOLS_ROOT/tools" -o "$TOOLS_BIN/linux-$SUPPLY_ARCH/cosign" github.com/sigstore/cosign/v3/cmd/cosign || return 1
  tools_build github.com/sigstore/cosign/v3/cmd/cosign || return 1
  SUPPLY_COSIGN="$TOOLS_BIN/linux-$SUPPLY_ARCH/cosign"
  rm -rf "$supply_work" && mkdir -p "$supply_work" || return 1
  # Made once, never overwritten: an incomplete or readable key is refused, not mended.
  if [ ! -e "$supply_dir/cosign.key" ] && [ ! -e "$supply_dir/cosign.pub" ] && [ ! -e "$supply_dir/env" ]; then
    (umask 077 && mkdir -p "$supply_dir" && printf 'COSIGN_PASSWORD=%s\n' "$(openssl rand -hex 32)" >"$supply_dir/env") || return 1
    supply_cosign rw generate-key-pair --output-key-prefix /k/cosign >/dev/null || return 1
    chmod 600 "$supply_dir/cosign.key" "$supply_dir/cosign.pub" "$supply_dir/env" || return 1
    echo "supply: made the devnet's signing key, .devnet/signing" >&2
  fi
  local f m
  for f in cosign.key cosign.pub env; do
    [ -f "$supply_dir/$f" ] || { echo "supply: .devnet/signing has no $f; remove the directory to make a new key" >&2; return 1; }
    m="$(stat -c '%a' "$supply_dir/$f" 2>/dev/null || stat -f '%Lp' "$supply_dir/$f")"
    [ "$m" = 600 ] || { echo "supply: .devnet/signing/$f is mode $m, not 600" >&2; return 1; }
  done
}

# supply_cosign <ro|rw> <cosign arguments...>: cosign in its container. The key's
# directory is /k (read-only unless rw), supply_work is /w.
supply_cosign() {
  local mode="$1"
  shift
  docker run --rm --network "$egress_network" --user "$(id -u):$(id -g)" --read-only --tmpfs /tmp -e HOME=/tmp \
    --cap-drop ALL --security-opt no-new-privileges --env-file "$supply_dir/env" \
    -v "$supply_dir:/k:$mode" -v "$supply_work:/w:ro" -v "$SUPPLY_COSIGN:/cosign:ro" \
    --entrypoint /cosign "$supply_base" "$@"
}

# supply_get <registry container> <path under /v2/> <accept>: what a registry serves,
# asked from inside its container. A cache has the egress proxy in its environment,
# which is not for this.
supply_get() {
  docker exec -e http_proxy= -e HTTP_PROXY= "$1" wget -q -O- --header "Accept: $3" "http://127.0.0.1:5000/v2/$2"
}

# supply_done <repository under the internal registry> <digest>: this key signed the
# image, and the registry still holds its signature and attestations.
supply_done() {
  local t="sha256-${2#sha256:}"
  grep -qxF "$1@$2" "$supply_dir/signed" 2>/dev/null || return 1
  supply_get "$supply_local" "$1/manifests/$t.sig" "$supply_manifest" >/dev/null 2>&1 || return 1
  supply_get "$supply_local" "$1/manifests/$t.att" "$supply_manifest" >/dev/null 2>&1
}

# supply_built <name> <index digest>: the image built here as <name> and pushed with
# that index, signed and attested; prints its own digest.
supply_built() {
  local name="$1" digest="$2" index img att layers type blob n=0 ref
  supply_up || return 1
  index="$(supply_get "$supply_local" "$name/manifests/$digest" "$supply_index")" || { echo "supply: no index $digest for $name" >&2; return 1; }
  img="$(jq -r '[.manifests[] | select(.annotations["vnd.docker.reference.type"] != "attestation-manifest") | .digest][0] // empty' <<<"$index")"
  att="$(jq -r --arg d "$img" '[.manifests[] | select(.annotations["vnd.docker.reference.digest"] == $d) | .digest][0] // empty' <<<"$index")"
  [ -n "$img" ] && [ -n "$att" ] || { echo "supply: $name's index $digest holds no image with an attestation manifest" >&2; return 1; }
  ref="$registry_local/$name@$img"
  if ! supply_done "$name" "$img"; then
    layers="$(supply_get "$supply_local" "$name/manifests/$att" "$supply_manifest" \
      | jq -r '.layers[] | "\(.annotations["in-toto.io/predicate-type"] // "") \(.digest)"')" || return 1
    supply_cosign ro sign "${supply_sign[@]}" "$ref" >/dev/null 2>"$supply_work/err" || { cat "$supply_work/err" >&2; return 1; }
    for type in "$supply_spdx" "$supply_slsa"; do
      n=$((n + 1))
      blob="$(awk -v t="$type" '$1 == t { print $2; exit }' <<<"$layers")"
      [ -n "$blob" ] || { echo "supply: $name's attestation manifest holds no $type" >&2; return 1; }
      supply_get "$supply_local" "$name/blobs/$blob" '*/*' | jq -e '.predicate' >"$supply_work/$name-$n.json" || return 1
      supply_cosign ro attest "${supply_sign[@]}" --type "$type" --predicate "/w/$name-$n.json" "$ref" >/dev/null 2>"$supply_work/err" \
        || { cat "$supply_work/err" >&2; return 1; }
    done
    echo "$name@$img" >>"$supply_dir/signed"
    echo "supply: signed $name ${img:0:19}…, with its SBOM and provenance" >&2
  fi
  echo "$img"
}

# supply_promote <reference pinned by digest>: the image promoted into the internal
# registry, signed and attested; prints its reference there.
supply_promote() {
  local f host rest path tag digest cache m pd repo
  supply_up || return 1
  f="$(makers_full "$1")"
  case "$f" in *@sha256:*) ;; *) echo "supply: $1 is not pinned by digest" >&2; return 1 ;; esac
  host="${f%%/*}"
  rest="${f#*/}"
  digest="${rest##*@}"
  rest="${rest%@*}"
  path="${rest%%:*}"
  tag="${rest#"$path"}"
  tag="${tag#:}"
  [ -n "$tag" ] || tag=untagged
  cache="$(awk -v r="$host" '$1 == r { print $2; exit }' <<<"$registry_caches")"
  [ -n "$cache" ] || { echo "supply: no cache fronts $host, for $1" >&2; return 1; }
  m="$(supply_get "$cache" "$path/manifests/$digest" "$supply_index, $supply_manifest")" || { echo "supply: $cache could not serve $1" >&2; return 1; }
  pd="$(jq -r --arg a "$SUPPLY_ARCH" 'if .manifests then ([.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | .digest][0] // empty) else "self" end' <<<"$m")"
  [ "$pd" != self ] || pd="$digest"
  [ -n "$pd" ] || { echo "supply: $1 has no linux/$SUPPLY_ARCH image" >&2; return 1; }
  repo="$host/$path"
  if ! supply_done "$repo" "$pd"; then
    makers_verify "$f" "$supply_work" || { echo "supply: not promoted: $MAKERS_ERROR" >&2; return 1; }
    supply_cosign ro copy --allow-http-registry --force "$cache:5000/$path@$pd" "$registry_local/$repo:$tag" >/dev/null 2>"$supply_work/err" \
      || { cat "$supply_work/err" >&2; return 1; }
    jq -n --arg s "$f" --arg p "linux/$SUPPLY_ARCH" --arg m "$pd" --arg c "$cache" --arg k "$MAKERS_KIND" \
      '{source: $s, platform: $p, manifest: $m, cache: $c, maker: $k}' >"$supply_work/promotion.json"
    supply_cosign ro sign "${supply_sign[@]}" "$registry_local/$repo@$pd" >/dev/null 2>"$supply_work/err" || { cat "$supply_work/err" >&2; return 1; }
    supply_cosign ro attest "${supply_sign[@]}" --type "$supply_promotion" --predicate /w/promotion.json "$registry_local/$repo@$pd" >/dev/null 2>"$supply_work/err" \
      || { cat "$supply_work/err" >&2; return 1; }
    echo "$repo@$pd" >>"$supply_dir/signed"
    echo "supply: promoted $host/$path:$tag (maker: $MAKERS_KIND), linux/$SUPPLY_ARCH ${pd:0:19}…" >&2
  fi
  echo "$registry_local/$repo@$pd"
}
