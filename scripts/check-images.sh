#!/usr/bin/env bash
# Fails on any container image that is not pinned by digest: every `image:` in a tracked
# manifest, every image a tracked script or the Makefile names in a variable
# (IMG=, *_image=, *_IMAGE :=), and every FROM of a tracked Dockerfile. A tag can be
# moved to other content; a digest cannot. Also fails on an image built from this
# repository that leaves out a package its command is built from, and on an image built
# anywhere but on the builder behind the egress proxy. An image built here is named in
# the cluster's manifests without a digest, from the cluster's own registry, since each
# build has its own: the script that applies them pins it by the digest it pushed it
# with, and lints that (scripts/lib/k8s.sh, k8s_pin_built).
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
bad=0
report() { echo "$1: not pinned by digest: $2"; bad=$((bad + 1)); }

while IFS= read -r f; do
  while IFS= read -r line; do
    ref="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*image:[[:space:]]*//')"
    case "$ref" in *@sha256:*|settled-registry-local:5000/*) ;; *) report "$f" "$ref" ;; esac
  done < <(grep -E '^[[:space:]]*image:' "$f" || true)
done < <(git ls-files '*.yaml' '*.yml')

while IFS= read -r f; do
  while IFS= read -r line; do
    case "$line" in *@sha256:*) ;; *) report "$f" "$line" ;; esac
  done < <(grep -E '^[[:space:]]*(IMG|[A-Za-z_]*_image)=|^[A-Z_]*_IMAGE[[:space:]]*:=' "$f" || true)
done < <(git ls-files '*.sh' 'Makefile')

# Base images of the tool images the repository builds.
while IFS= read -r f; do
  while IFS= read -r line; do
    ref="$(printf '%s' "$line" | awk '{ print $2 }')"
    case "$ref" in *@sha256:*) ;; *) report "$f" "$ref" ;; esac
  done < <(grep -iE '^[[:space:]]*FROM[[:space:]]' "$f" || true)
done < <(git ls-files '*Dockerfile')

# Each image built from this repository gets every package of the module its command
# is built from: the Dockerfile copies it and the .dockerignore lets it in. A package
# added to the command and left out fails here, not at the next deploy.
module="$(go list -m)"
missing=0
while IFS= read -r f; do
  cmd="$(sed -nE 's#^RUN .*go build .* \./(cmd/[a-z0-9-]+)$#\1#p' "$f" | head -1)"
  [ -n "$cmd" ] || continue
  while IFS= read -r dir; do
    grep -qxE "COPY $dir $dir" "$f" || { echo "$f: does not copy $dir, which $cmd is built from"; missing=$((missing + 1)); }
    grep -qx "!$dir" .dockerignore || { echo ".dockerignore: keeps out $dir, which $cmd is built from ($f)"; missing=$((missing + 1)); }
  done < <(go list -deps "./$cmd" | sed -n "s#^$module/##p")
done < <(git ls-files '*Dockerfile')

# Every image the repository builds is built on the builder behind the egress proxy
# (scripts/lib/egress.sh): no docker build, and no compose build or up --build, but
# there. egress.sh itself builds the proxy's image, which has no step that reaches the
# network; this file names the commands it looks for.
offbuilder=0
while IFS= read -r hit; do
  echo "$hit: builds an image off the builder behind the egress proxy"
  offbuilder=$((offbuilder + 1))
done < <(git grep -nE '(^|[^a-z_])docker (buildx )?build |\$\((BRIDGE|OBS|L1|L2)\) (build|up\b.*--build)|docker compose .*(build|--build)' -- '*.sh' 'Makefile' \
  | grep -vE '^scripts/(lib/egress|check-images)\.sh:' | grep -v -- '--builder settled-builder' || true)

if [ "$bad" -gt 0 ] || [ "$missing" -gt 0 ] || [ "$offbuilder" -gt 0 ]; then
  echo "check-images: $bad image(s) not pinned by digest, $missing package(s) missing from an image's build, $offbuilder build(s) off the builder"
  exit 1
fi
echo "check-images: ok"
