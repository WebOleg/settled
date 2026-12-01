#!/usr/bin/env bash
# Drill: a true super root disputed down to the VM (docs/faultproofs/game.md). On the type
# 9 game that make drill-kona-game registers and op-challenger plays, an account with no
# role posts the chain's true root; another, the attacker, disputes it and answers every
# move of op-challenger, who defends it, with a wrong claim, through the super-root
# levels, across the split and down the execution trace to the last level. A claim there
# can only be countered by step(): the MIPS VM on the L1 executes one instruction of
# kona-client, and the attacker's claim falls. The game must resolve DEFENDER_WINS.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
fail() { echo "kona-step: FAIL: $*"; exit 1; }
bin="$(mktemp -d)"
trap 'rm -rf "$bin"' EXIT
go build -o "$bin/" ./cmd/l2-kona-game

echo "== Type 9 and the challenger =="
"$bin/l2-kona-game" -register >/dev/null || fail "type 9 is not registered: make drill-kona-game first"
scripts/faultproofs/challenger-up.sh | tail -1 || fail "op-challenger is not up"

echo
echo "== The dispute =="
mnemonic="$(scripts/devnet/mnemonic.sh)"
SETTLED_DEVNET_MNEMONIC="$mnemonic" "$bin/l2-kona-game" -dispute -timeout 50m || fail "the dispute did not end at the VM's step with the truth winning"
echo "kona-step: ok"
