#!/usr/bin/env bash
# Known vulnerabilities in what the repository builds and in every image it runs.
# - govulncheck, pinned in tools/go.mod, on the module and on the tools tools/go.mod
#   builds: fails on any known vulnerability that has a fix, called or not, since a
#   binary holds every module the build selects.
# - The makers' signatures: an image whose maker signs it with cosign (signers below)
#   must carry a signature by that maker's identity, checked by cosign, pinned in
#   tools/go.mod, against the Sigstore transparency log. Trivy's own image is one of
#   them, so Trivy runs only after its release workflow is shown to have signed it.
# - The OP Stack's images (us-docker.pkg.dev/oplabs-tools-artifacts/images/op-*) carry
#   a signed SLSA provenance instead: each must be shown, by cosign, built and signed by
#   the image workflows of ethereum-optimism/factory at a commit, called from
#   ethereum-optimism/optimism at the release tag of that image and version (for
#   op-node v1.21.0, refs/tags/op-node/v1.21.0), both in the signing certificate and in
#   the provenance it signs. An image built from a branch, another tag or another
#   repository fails.
# - Trivy, in its image pinned by digest, with no Docker socket, a read-only root and no
#   capabilities; it pulls each image from its registry itself, on a network with no way
#   out but the egress proxy (scripts/lib/egress.sh), as the role trivy, which may reach
#   only the hosts infra/egress/acl.yaml lists for it. Every connection the proxy refused
#   during the run is a finding. The proxy's own image, built here, is scanned with the
#   images built here.
#   - An image built here from a Go command, which the devnet deploys: fails on any
#     CRITICAL or HIGH that has a fix.
#   - Every image pinned by digest: fails on any CRITICAL that has a fix, unless
#     security/vuln-exceptions.json accepts it for that image and tag, with the reason
#     and a date at most 180 days ahead after which it no longer does. An exception that
#     has expired, or that no finding needs any more, fails too.
# The databases and the signature checks need the network: a dropped connection is
# tried again, anything else fails at once.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
export GOTOOLCHAIN=local
# shellcheck source=scripts/lib/tools.sh
. scripts/lib/tools.sh
# shellcheck source=scripts/lib/egress.sh
. scripts/lib/egress.sh

trivy_image="docker.io/aquasec/trivy:0.76.2@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb"
trivy_dbs="mirror.gcr.io/aquasec/trivy-db:2 ghcr.io/aquasecurity/trivy-db:2"
exceptions="security/vuln-exceptions.json"
github_oidc="https://token.actions.githubusercontent.com"
# <image name without tag> <identity, {tag} for the image's tag> <OIDC issuer>
signers="docker.io/aquasec/trivy https://github.com/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/v{tag} $github_oidc
gcr.io/distroless/static-debian12 keyless@distroless.iam.gserviceaccount.com https://accounts.google.com
ghcr.io/foundry-rs/foundry https://github.com/foundry-rs/foundry/.github/workflows/docker-publish.yml@refs/tags/{tag} $github_oidc"
transient='unexpected EOF|connection reset|connection refused|timeout|TLS handshake|broken pipe|no such host|temporary failure|i/o timeout| 50[234] '

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bad=0
finding() { echo "check-vuln: $*"; bad=$((bad + 1)); }

# retry <what> <output file> <command...>: up to three runs, 10 and 20 s apart, while the
# error reads as a dropped connection.
retry() {
  local what="$1" out="$2" n
  shift 2
  for n in 1 2 3; do
    if "$@" >"$out" 2>"$work/err"; then return 0; fi
    grep -qiE "$transient" "$work/err" || break
    [ "$n" = 3 ] || sleep $((n * 10))
  done
  echo "check-vuln: $what failed:"
  grep -v '^[[:space:]]*$' "$work/err" | tail -5 | sed 's/^/  /'
  return 1
}

tools_build golang.org/x/vuln/cmd/govulncheck github.com/sigstore/cosign/v3/cmd/cosign

# govulncheck <label> <arguments...>
govulncheck() {
  local label="$1" n
  shift
  retry "govulncheck on $label" "$work/gv.json" "$TOOLS_BIN/govulncheck" -format json "$@" || { bad=$((bad + 1)); return 0; }
  n="$(jq -rs '[.[] | select(.finding) | .finding | select((.fixed_version // "") != "") | .osv] | unique | length' "$work/gv.json")"
  if [ "$n" = 0 ]; then
    echo "govulncheck      $label: no known vulnerability with a fix"
    return 0
  fi
  finding "$label holds $n known vulnerabilities with a fix:"
  jq -rs '[.[] | select(.finding) | .finding | select((.fixed_version // "") != "")] | group_by(.osv) | .[]
    | "  \(.[0].osv)  \(.[0].trace[0].module) \(.[0].trace[0].version) -> \(.[0].fixed_version)"' "$work/gv.json" | head -20
}
govulncheck "the module" ./...
# shellcheck disable=SC2046
govulncheck "the tools of tools/go.mod" -C tools $(go -C tools list tool)

# Every image pinned in a tracked file, and Trivy's own, named here whatever git tracks.
pins="$({ git grep -hoE '[a-z0-9][a-z0-9./_-]*:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' -- '*.yaml' '*.yml' '*.sh' 'Makefile' '*Dockerfile'; echo "$trivy_image"; } | sort -u)"
# full <reference>: the reference with its registry, as cosign and Trivy name it.
full() {
  case "${1%%/*}" in
    *.*|*:*) [ "${1%%/*}" != "$1" ] && { echo "$1"; return; } ;;
  esac
  case "$1" in */*) echo "docker.io/$1" ;; *) echo "docker.io/library/$1" ;; esac
}

signed=0
trivy_signed=0
while read -r name identity issuer; do
  [ -n "$name" ] || continue
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    f="$(full "$ref")"
    case "$f" in "$name":*) ;; *) continue ;; esac
    tag="${f#"$name":}"
    tag="${tag%@sha256:*}"
    id="${identity//\{tag\}/$tag}"
    if retry "the signature of $f" "$work/sig.json" "$TOOLS_BIN/cosign" verify \
        --certificate-identity "$id" --certificate-oidc-issuer "$issuer" "$f"; then
      signed=$((signed + 1))
      [ "$f" = "$trivy_image" ] && trivy_signed=1
    else
      finding "$name:$tag is not signed by $id"
    fi
  done <<<"$pins"
done <<<"$signers"
echo "signatures       $signed pinned images signed by their makers' identity, checked against the transparency log"
op_repo="us-docker.pkg.dev/oplabs-tools-artifacts/images"
op_factory='^https://github\.com/ethereum-optimism/factory/\.github/workflows/(build-images|apko-publish)\.yaml@[0-9a-f]{40}$'
op_signed=0
op_pinned=0
while IFS= read -r ref; do
  f="$(full "$ref")"
  case "$f" in "$op_repo"/op-*) ;; *) continue ;; esac
  op_pinned=$((op_pinned + 1))
  component="${f#"$op_repo"/}"
  component="${component%%:*}"
  tag="${f#*:}"
  tag="${tag%@sha256:*}"
  want="refs/tags/$component/$tag"
  if ! retry "the provenance of $f" "$work/prov.json" "$TOOLS_BIN/cosign" verify-attestation --type slsaprovenance1 \
      --certificate-identity-regexp "$op_factory" --certificate-oidc-issuer "$github_oidc" \
      --certificate-github-workflow-repository ethereum-optimism/optimism --certificate-github-workflow-ref "$want" "$f"; then
    finding "$component:$tag has no provenance signed by ethereum-optimism/factory for $want"
    continue
  fi
  src="$(jq -rs 'first | .payload | @base64d | fromjson | .predicate.buildDefinition.externalParameters.workflow | "\(.repository) \(.ref)"' "$work/prov.json")"
  if [ "$src" = "https://github.com/ethereum-optimism/optimism $want" ]; then
    op_signed=$((op_signed + 1))
  else
    finding "$component:$tag: its provenance names $src, not ethereum-optimism/optimism at $want"
  fi
done <<<"$pins"
echo "provenance       $op_signed of $op_pinned OP Stack images built by ethereum-optimism/factory from their release tag"
[ "$trivy_signed" = 1 ] || { echo "check-vuln: Trivy's image is not shown signed by its release workflow; it is not run"; exit 1; }
since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
egress_up
egress_opts trivy

retry "pulling Trivy" /dev/null docker pull -q "$trivy_image" || exit 1
trivy() {
  docker run --rm --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
    "${EGRESS_OPTS[@]}" -e TRIVY_SKIP_VERSION_CHECK=true -e TRIVY_DISABLE_TELEMETRY=true \
    -v settled-trivy-cache:/cache -v "$work/in:/in:ro" "$trivy_image" "$@"
}
mkdir -p "$work/in"
db=""
for repo in $trivy_dbs; do
  if retry "Trivy's database from $repo" /dev/null trivy image --cache-dir /cache --download-db-only --db-repository "$repo" --quiet; then
    db="$repo"
    break
  fi
done
[ -n "$db" ] || exit 1
echo "trivy            $(full "$trivy_image" | sed 's/@sha256:.*//'), out through the egress proxy only, as role trivy, database $(trivy version --cache-dir /cache --format json 2>/dev/null | jq -r '.VulnerabilityDB.UpdatedAt // "?"' | cut -c1-16) from $db"

[ -f "$exceptions" ] || { echo "check-vuln: $exceptions is missing"; exit 1; }
jq -e 'type == "object" and all(.[]; type == "array" and all(.[]; (.id | type) == "string" and (.package | type) == "string"
  and (.until | type) == "string" and (.until | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and (.why | type) == "string" and (.why | length) > 40))' \
  "$exceptions" >/dev/null || { echo "check-vuln: every entry of $exceptions needs id, package, until (YYYY-MM-DD) and why"; exit 1; }
platform="linux/$(docker version -f '{{.Server.Arch}}')"

# pinned <reference>: CRITICAL with a fix fails, unless an exception for this image and
# tag accepts it.
pinned() {
  local ref="$1" name out
  name="${ref%@sha256:*}"
  retry "Trivy on $name" "$work/r.json" trivy image --cache-dir /cache --skip-db-update --scanners vuln --format json --quiet \
    --timeout 20m --image-src remote --platform "$platform" "$(full "$ref")" || { bad=$((bad + 1)); return 0; }
  out="$(jq -r --arg name "$name" --slurpfile e "$exceptions" '
    ($e[0][$name] // []) as $exc
    | (now | strftime("%Y-%m-%d")) as $today | (now + 180 * 86400 | strftime("%Y-%m-%d")) as $limit
    | ([.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL" and (.FixedVersion // "") != "") | {id: .VulnerabilityID, package: .PkgName}] | unique) as $crit
    | ([.Results[]?.Vulnerabilities[]? | select(.Severity == "HIGH") | .VulnerabilityID + .PkgName] | unique | length) as $high
    | [$crit[] | . as $c | select(any($exc[]; .id == $c.id and .package == $c.package and .until >= $today) | not)] as $open
    | [$exc[] | select(.until < $today)] as $expired
    | [$exc[] | select(.until > $limit)] as $far
    | [$exc[] | . as $x | select(any($crit[]; .id == $x.id and .package == $x.package) | not)] as $stale
    | "\(if ($open + $expired + $far + $stale | length) == 0 then "ok" else "fail" end)\t\($crit | length)\t\(($crit | length) - ($open | length))\t\($high)",
      ($open[] | "  open: \(.id) in \(.package)"),
      ($expired[] | "  expired on \(.until): the exception for \(.id) in \(.package)"),
      ($far[] | "  until \(.until) is more than 180 days ahead: \(.id) in \(.package)"),
      ($stale[] | "  no longer needed: the exception for \(.id) in \(.package)")' "$work/r.json")"
  IFS=$'\t' read -r verdict crit accepted high <<<"$(head -1 <<<"$out")"
  printf '%-58s CRITICAL with a fix %s (%s accepted), HIGH %s\n' "${name:0:58}" "$crit" "$accepted" "$high"
  if [ "$verdict" != ok ]; then
    finding "$name:"
    tail -n +2 <<<"$out"
  fi
}
while IFS= read -r ref; do
  [ -n "$ref" ] && pinned "$ref"
done <<<"$pins"
# An exception for an image no longer pinned is no longer needed.
while IFS= read -r name; do
  grep -qF -- "$name@sha256:" <<<"$pins" || finding "$exceptions names $name, which is not pinned any more"
done < <(jq -r 'keys[]' "$exceptions")

# Images built here: CRITICAL or HIGH with a fix fails. Each image built from a Go
# command, and the egress proxy's.
# built <name> <image>: scans an image already in Docker.
built() {
  local d="$1" tag="$2" n
  docker save -o "$work/in/$d.tar" "$tag"
  # docker save writes the archive readable by its owner only. Trivy runs as root with
  # every capability dropped, so it may not read a file another user owns (in CI the
  # runner's user does) unless others may: the archive holds no secret.
  chmod 0644 "$work/in/$d.tar"
  if retry "Trivy on $d" "$work/r.json" trivy image --cache-dir /cache --skip-db-update --scanners vuln --format json --quiet --input "/in/$d.tar"; then
    n="$(jq -r '[.Results[]?.Vulnerabilities[]? | select((.Severity == "CRITICAL" or .Severity == "HIGH") and (.FixedVersion // "") != "") | .VulnerabilityID + .PkgName] | unique | length' "$work/r.json")"
    printf '%-58s CRITICAL or HIGH with a fix %s\n' "$d (built here)" "$n"
    if [ "$n" != 0 ]; then
      finding "$d, built here, holds $n CRITICAL or HIGH with a fix:"
      jq -r '[.Results[]?.Vulnerabilities[]? | select((.Severity == "CRITICAL" or .Severity == "HIGH") and (.FixedVersion // "") != "")]
        | unique_by([.VulnerabilityID, .PkgName]) | .[:10][] | "  \(.Severity) \(.VulnerabilityID) \(.PkgName) \(.InstalledVersion) -> \(.FixedVersion)"' "$work/r.json"
    fi
  else
    bad=$((bad + 1))
  fi
  rm -f "$work/in/$d.tar"
}
while IFS= read -r f; do
  grep -qE '^RUN .*go build ' "$f" || continue
  d="$(basename "$(dirname "$f")")"
  tag="settled-check-vuln-$d:latest"
  egress_build_image -f "$f" -t "$tag" . >/dev/null 2>"$work/build.err" || { finding "could not build $f:"; tail -5 "$work/build.err"; continue; }
  built "$d" "$tag"
  docker image rm -f "$tag" >/dev/null 2>&1 || true
done < <(git ls-files '*Dockerfile')
built egress-proxy "$(egress_tag)"

# Every connection the proxy decided during the run, by role.
report="$(egress_report "$since")"
allowed="$(grep -c $'\tallowed$' <<<"$report" || true)"
refused="$(grep -v $'\tallowed$' <<<"$report" | grep -c . || true)"
echo "egress           $allowed connections allowed ($(grep $'\tallowed$' <<<"$report" | cut -f1 | sort | uniq -c | awk '{printf "%s%s %s", sep, $2, $1; sep=", "}')); $refused refused"
if [ "$refused" != 0 ]; then
  finding "the egress proxy refused connections infra/egress/acl.yaml does not allow:"
  grep -v $'\tallowed$' <<<"$report" | grep . | sort | uniq -c | sed 's/^ */  /'
fi

if [ "$bad" -gt 0 ]; then
  echo "check-vuln: $bad finding(s)"
  exit 1
fi
echo "check-vuln: ok"
