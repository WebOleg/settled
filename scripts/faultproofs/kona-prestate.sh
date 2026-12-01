#!/usr/bin/env bash
# kona-prestate.sh [--check]: builds kona-client, the program the CANNON_KONA dispute
# game runs, for the devnet's L2, and its absolute prestate, the hash a game of that type
# commits to (docs/faultproofs/kona.md).
#
# kona-client embeds the configs of the chains it can prove, and those of their L1s: as
# released it knows only mainnet, Sepolia and Holesky, and refuses at build time a
# custom chain on any other L1, such as the devnet's. infra/kona/registry-custom-l1s.patch
# lets a build's custom configs hold the L1's config too. The source is the optimism
# monorepo at the commit infra/kona/source.env pins, kept in KONA_SRC between runs.
#
# Steps: the source at the pinned commit, checked, and the patch applied; the L2's custom
# configs (scripts/faultproofs/kona-configs.sh); kona-registry's tests with those configs,
# natively, the L1 shown embedded, and the rollup config kona derives for the L2
# compared with the one op-node runs, field by field. With --check, that is all. Without,
# the reproducible prestate build (Docker, linux/amd64), the hash, and the chain and its
# L1 found in the program; the results in .devnet/kona.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
root="$PWD"
# The pins, read as data: source.env is not run.
pin() { sed -n "s/^$1=\([^ ]*\)\$/\1/p" infra/kona/source.env; }
KONA_REPO="$(pin KONA_REPO)"
KONA_TAG="$(pin KONA_TAG)"
KONA_COMMIT="$(pin KONA_COMMIT)"
mode=prestate
[ "${1:-}" = --check ] && mode=check
src="${KONA_SRC:-$HOME/.cache/settled-kona/optimism}"
out="$root/.devnet/kona"
fail() { echo "kona-prestate: FAIL: $*"; exit 1; }
[[ "$KONA_REPO" == https://* && -n "$KONA_TAG" && "$KONA_COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "infra/kona/source.env does not pin a repository, a tag and a commit"
for t in git jq cargo rustup; do command -v "$t" >/dev/null || fail "$t is not installed"; done
if [ "$mode" = prestate ]; then
  for t in docker just; do command -v "$t" >/dev/null || fail "$t is not installed"; done
fi

# The source, at the pinned commit only.
if [ ! -d "$src/.git" ]; then
  mkdir -p "$src"
  git -C "$src" init -q
  git -C "$src" remote add origin "$KONA_REPO"
fi
git -C "$src" fetch -q --depth 1 origin "$KONA_COMMIT"
git -C "$src" -c advice.detachedHead=false checkout -q --force FETCH_HEAD
[ "$(git -C "$src" rev-parse HEAD)" = "$KONA_COMMIT" ] || fail "the source is not at $KONA_COMMIT"
git -C "$src" clean -q -fd -- rust/kona/crates/protocol/registry
git -C "$src" apply "$root/infra/kona/registry-custom-l1s.patch" || fail "infra/kona/registry-custom-l1s.patch does not apply on $KONA_TAG"
channel="$(sed -n 's/^channel = "\(.*\)"$/\1/p' "$src/rust/rust-toolchain.toml")"
[ -n "$channel" ] || fail "no toolchain in rust/rust-toolchain.toml"
rustup toolchain install "$channel" --profile minimal >/dev/null 2>&1 || fail "rustup could not install Rust $channel"
echo "kona-prestate: $KONA_TAG at ${KONA_COMMIT:0:7}, infra/kona/registry-custom-l1s.patch applied; Rust $channel"

rm -rf "$out"
mkdir -p "$out"
scripts/faultproofs/kona-configs.sh "$out/configs"
l2="$(jq -r '.l2_chain_id' .devnet/l2/deployer/rollup.json)"

# kona-registry with the configs: its build checks, the L1 embedded, the L2's rollup config.
t0=$(date +%s)
if ! (cd "$src/rust" && KONA_CUSTOM_CONFIGS=true KONA_CUSTOM_CONFIGS_DIR="$out/configs" \
    KONA_CHECK_L2_CHAIN_ID="$l2" KONA_CHECK_ROLLUP_OUT="$out/kona-rollup.json" \
    cargo test --locked -q -p kona-registry --test custom_l1 --test build_checks) >"$out/check.log" 2>&1; then
  grep -E 'error|panicked|FAILED' "$out/check.log" | head -20 || true
  fail "kona-registry's tests fail with the L2's configs; the log is $out/check.log"
fi
tests="$(grep -E '^test result' "$out/check.log" | awk '{p += $4; f += $6} END {print p " passed, " f " failed"}')"
[ -s "$out/kona-rollup.json" ] || fail "the test wrote no rollup config"
echo "kona-prestate: kona-registry tests $tests in $(( $(date +%s) - t0 )) s; L1 $(jq -r '.l1_chain_id' "$out/kona-rollup.json") embedded"
fields='{block_time, max_sequencer_drift, seq_window_size, channel_timeout, l1_chain_id, l2_chain_id,
  batch_inbox_address, deposit_contract_address, l1_system_config_address, chain_op_config,
  regolith_time, canyon_time, delta_time, ecotone_time, fjord_time, granite_time, holocene_time,
  isthmus_time, jovian_time, karst_time, l1: .genesis.l1, l2: .genesis.l2, l2_time: .genesis.l2_time,
  system: (.genesis.system_config | {batcherAddr, overhead, scalar, gasLimit})}'
norm() { jq -S "$fields | walk(if type == \"string\" then ascii_downcase else . end)" "$1"; }
if ! diff <(norm .devnet/l2/deployer/rollup.json) <(norm "$out/kona-rollup.json") >"$out/rollup.diff"; then
  head -30 "$out/rollup.diff"
  fail "kona derives another rollup config for L2 $l2 than op-node runs (< op-node, > kona)"
fi
echo "kona-prestate: kona's rollup config for L2 $l2 equals op-node's in every consensus field compared"
[ "$mode" = prestate ] || { echo "kona-prestate: ok (--check)"; exit 0; }

# The reproducible prestate build, as the release's (Docker, linux/amd64).
t0=$(date +%s)
if ! (cd "$src" && KONA_CUSTOM_CONFIGS=true KONA_CUSTOM_CONFIGS_DIR="$out/configs" just reproducible-prestate-kona) >"$out/prestate.log" 2>&1; then
  tail -25 "$out/prestate.log" | cut -c1-220
  fail "the prestate build failed after $(( ($(date +%s) - t0) / 60 )) min; the log is $out/prestate.log"
fi
# Two programs: kona-client, for games on one chain's output roots, and its interop
# variant, for games on super roots, which this deployment plays (type 9,
# SUPER_CANNON_KONA). Each kept with its hash, as <hash>.bin.gz too, the name
# op-challenger looks a prestate up by.
l1id="$(jq -r '.l1_chain_id' .devnet/l2/deployer/rollup.json)"
for v in cannon:prestate cannon-interop:prestate-interop; do
  art="$src/rust/kona/prestate-artifacts-${v%%:*}"
  name="${v#*:}"
  hash="$(jq -r '.pre' "$art/prestate-proof.json")"
  [[ "$hash" =~ ^0x[0-9a-f]{64}$ ]] || fail "no absolute prestate in ${v%%:*}'s prestate-proof.json: $hash"
  mkdir -p "$out/$name"
  cp "$art/prestate-proof.json" "$out/$name/"
  cp "$art/prestate.bin.gz" "$out/$name/$hash.bin.gz"
  # The program carries the configs it was built with: the chain's name and its L1's id.
  # Searched in the unpacked state, not through a pipe: grep -q stops at the first
  # match, and the writer's broken pipe would fail the pipeline.
  gunzip -c "$art/prestate.bin.gz" >"$out/$name/state.bin"
  for want in settled-devnet "\"chainId\": *$l1id"; do
    LC_ALL=C grep -aqE "$want" "$out/$name/state.bin" || fail "$want is not in ${v%%:*}'s program: the custom configs were not embedded"
  done
  rm -f "$out/$name/state.bin"
  echo "$hash" >"$out/$name.hash"
  echo "kona-prestate: ${v%%:*}: absolute prestate $hash; settled-devnet and its L1 in the program"
done
echo "kona-prestate: ok, built in $(( ($(date +%s) - t0) / 60 )) min"
