#!/usr/bin/env bash
# shellcheck disable=SC2034 # MAKERS_KIND and MAKERS_ERROR are read by the caller
# Sourced by scripts/check-vuln.sh, which checks every image pinned in the repository,
# and by scripts/lib/supply.sh, which checks each third-party image again before it
# promotes it into the cluster's internal registry. Who made an image, shown by cosign
# (tools/go.mod, built by the caller into $TOOLS_BIN) against the Sigstore transparency
# log:
# - An image whose maker signs it with cosign (makers_signers) must carry a signature
#   by that maker's identity.
# - The OP Stack's images (us-docker.pkg.dev/oplabs-tools-artifacts/images/op-*) carry
#   a signed SLSA provenance instead: each must be shown built and signed by the image
#   workflows of ethereum-optimism/factory at a commit, called from
#   ethereum-optimism/optimism at the release tag of that image and version (for
#   op-node v1.21.0, refs/tags/op-node/v1.21.0), both in the signing certificate and in
#   the provenance it signs. An image built from a branch, another tag or another
#   repository fails.
# - Any other image's maker signs nothing: there is nothing to show.
# The checks need the network: a dropped connection is tried again, anything else fails
# at once.

makers_github_oidc="https://token.actions.githubusercontent.com"
# <image name without tag> <identity, {tag} for the image's tag> <OIDC issuer>
makers_signers="docker.io/aquasec/trivy https://github.com/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/v{tag} $makers_github_oidc
gcr.io/distroless/static-debian12 keyless@distroless.iam.gserviceaccount.com https://accounts.google.com
ghcr.io/foundry-rs/foundry https://github.com/foundry-rs/foundry/.github/workflows/docker-publish.yml@refs/tags/{tag} $makers_github_oidc
ghcr.io/sigstore/policy-controller/policy-controller https://github.com/sigstore/policy-controller/.github/workflows/release.yaml@refs/tags/{tag} $makers_github_oidc"
makers_op_repo="us-docker.pkg.dev/oplabs-tools-artifacts/images"
makers_op_factory='^https://github\.com/ethereum-optimism/factory/\.github/workflows/(build-images|apko-publish)\.yaml@[0-9a-f]{40}$'
makers_transient='unexpected EOF|connection reset|connection refused|timeout|TLS handshake|broken pipe|no such host|temporary failure|i/o timeout| 50[234] '

# makers_full <reference>: the reference with its registry, as cosign and Trivy name it.
makers_full() {
  case "${1%%/*}" in
    *.*|*:*) [ "${1%%/*}" != "$1" ] && { echo "$1"; return; } ;;
  esac
  case "$1" in */*) echo "docker.io/$1" ;; *) echo "docker.io/library/$1" ;; esac
}

# makers_retry <what> <output file> <error file> <command...>: up to three runs, 10 and
# 20 s apart, while the error reads as a dropped connection. On failure the last lines of
# the error are in the error file.
makers_retry() {
  local what="$1" out="$2" err="$3" n
  shift 3
  for n in 1 2 3; do
    if "$@" >"$out" 2>"$err"; then return 0; fi
    grep -qiE "$makers_transient" "$err" || break
    [ "$n" = 3 ] || sleep $((n * 10))
  done
  { echo "$what failed:"; grep -v '^[[:space:]]*$' "$err" | tail -5 | sed 's/^/  /'; } >"$err.last"
  mv "$err.last" "$err"
  return 1
}

# makers_verify <full reference> <work directory>: returns 0 when the image is shown made
# by its maker, or when its maker signs nothing; sets MAKERS_KIND to signed, provenance
# or none. Returns 1 otherwise, with MAKERS_ERROR saying why.
makers_verify() {
  local f="$1" w="$2" name identity issuer tag id component want src
  MAKERS_KIND=none
  MAKERS_ERROR=""
  while read -r name identity issuer; do
    case "$f" in "$name":*) ;; *) continue ;; esac
    tag="${f#"$name":}"
    tag="${tag%@sha256:*}"
    id="${identity//\{tag\}/$tag}"
    if makers_retry "the signature of $f" "$w/makers.json" "$w/makers.err" "$TOOLS_BIN/cosign" verify \
        --certificate-identity "$id" --certificate-oidc-issuer "$issuer" "$f"; then
      MAKERS_KIND=signed
      return 0
    fi
    MAKERS_ERROR="$name:$tag is not signed by $id; $(tr '\n' ' ' <"$w/makers.err")"
    return 1
  done <<<"$makers_signers"
  case "$f" in "$makers_op_repo"/op-*) ;; *) return 0 ;; esac
  component="${f#"$makers_op_repo"/}"
  component="${component%%:*}"
  tag="${f#*:}"
  tag="${tag%@sha256:*}"
  want="refs/tags/$component/$tag"
  if ! makers_retry "the provenance of $f" "$w/makers.json" "$w/makers.err" "$TOOLS_BIN/cosign" verify-attestation --type slsaprovenance1 \
      --certificate-identity-regexp "$makers_op_factory" --certificate-oidc-issuer "$makers_github_oidc" \
      --certificate-github-workflow-repository ethereum-optimism/optimism --certificate-github-workflow-ref "$want" "$f"; then
    MAKERS_ERROR="$component:$tag has no provenance signed by ethereum-optimism/factory for $want; $(tr '\n' ' ' <"$w/makers.err")"
    return 1
  fi
  src="$(jq -rs 'first | .payload | @base64d | fromjson | .predicate.buildDefinition.externalParameters.workflow | "\(.repository) \(.ref)"' "$w/makers.json")"
  if [ "$src" != "https://github.com/ethereum-optimism/optimism $want" ]; then
    MAKERS_ERROR="$component:$tag: its provenance names $src, not ethereum-optimism/optimism at $want"
    return 1
  fi
  MAKERS_KIND=provenance
}
