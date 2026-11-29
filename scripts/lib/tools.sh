#!/usr/bin/env bash
# Sourced by the scripts that run a Go tool. tools_build builds the tools tools/go.mod
# pins, with their sums checked by Go against tools/go.sum, into .devnet/bin, which is
# not tracked: the same versions on every machine and in CI. GOTOOLCHAIN=local: the Go
# the repository pins builds them, or the build fails; Go does not fetch a newer
# toolchain for a tool that asks for one.

TOOLS_ROOT="$(git rev-parse --show-toplevel)"
TOOLS_BIN="$TOOLS_ROOT/.devnet/bin"
export TOOLS_ROOT TOOLS_BIN

tools_build() {
  mkdir -p "$TOOLS_BIN"
  GOTOOLCHAIN=local go build -C "$TOOLS_ROOT/tools" -o "$TOOLS_BIN/" "$@"
}
