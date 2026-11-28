#!/usr/bin/env bash
# One Go release everywhere, then gofmt, go vet and go test on every Go package. The
# ledger's tests need PostgreSQL: a throwaway server in the devnet's pinned image, removed
# when the tests end (scripts/lib/postgres.sh).
set -euo pipefail
# The checks run on the Go installed here, never on one go fetches by itself.
export GOTOOLCHAIN=local

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/postgres.sh
. scripts/lib/postgres.sh

# go.mod's go line names the Go release. The go running this check, CI (actions/setup-go)
# and the build stage of every image built here must be that same release, so a Go
# security release is taken everywhere in one commit, or nowhere.
want="$(sed -n 's/^go \([0-9][0-9.]*\)$/\1/p' go.mod)"
case "$want" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "check-go: go.mod names no Go patch release: go ${want:-none}"; exit 1 ;; esac
skew=0
[ "$(go env GOVERSION)" = "go$want" ] || { echo "check-go: running $(go env GOVERSION); go.mod names go$want"; skew=$((skew + 1)); }
workflows=0
while IFS= read -r f; do
  while IFS= read -r v; do
    workflows=$((workflows + 1))
    [ "$v" = "$want" ] || { echo "check-go: $f sets up Go $v; go.mod names $want"; skew=$((skew + 1)); }
  done < <(sed -n 's/^ *go-version: *\([^ ]*\) *$/\1/p' "$f")
done < <(git ls-files '.github/workflows/*.yml')
[ "$workflows" -gt 0 ] || { echo "check-go: no workflow sets up Go"; skew=$((skew + 1)); }
while IFS= read -r f; do
  while IFS= read -r v; do
    [ "$v" = "$want" ] || { echo "check-go: $f builds with golang:$v; go.mod names $want"; skew=$((skew + 1)); }
  done < <(sed -nE 's/^FROM golang:([0-9][0-9.]*)-[^ ]* .*/\1/p' "$f")
done < <(git ls-files '*Dockerfile')
[ "$skew" = 0 ] || exit 1

files="$(gofmt -l cmd internal)"
if [ -n "$files" ]; then
  echo "check-go: not formatted with gofmt:"
  echo "$files"
  exit 1
fi
go vet ./...

name="settled-check-go-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
start_postgres "$name"
SETTLED_TEST_POSTGRES="postgres://admin:${PG_PASSWORD}@127.0.0.1:${PG_PORT}/postgres?sslmode=disable" go test -count=1 ./...
echo "check-go: ok, Go $want in go.mod, here, in CI and in every image built here"
