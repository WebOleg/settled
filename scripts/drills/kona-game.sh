#!/usr/bin/env bash
# Drill: a wrong super root in the permissionless kona game (docs/faultproofs/game.md).
# Type 9, SUPER_CANNON_KONA, is registered on the DisputeGameFactory with kona's interop
# prestate for this L2 (cmd/l2-kona-game -register; the respected type stays 5), and
# op-challenger plays it (scripts/faultproofs/challenger-up.sh). Then an account that
# holds no role creates a game whose root claims the verifier's safe L2 block with a
# wrong output root, posting the bond as anyone may. The challenger counters the root;
# the attacker does not answer; when the attacker's clock runs out the root counts as
# countered, and the game resolves CHALLENGER_WINS: no guardian, no blacklist.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
fail() { echo "kona-game: FAIL: $*"; exit 1; }
bin="$(mktemp -d)"
trap 'rm -rf "$bin"' EXIT
go build -o "$bin/" ./cmd/l2-kona-game

echo "== Type 9 =="
# The factory's owner, the chain admin, pays for the registration.
scripts/devnet/l2-fund.sh | grep -E '^(chain-admin|l2-fund)' || fail "the chain admin is not funded"
"$bin/l2-kona-game" -register || fail "type 9 is not registered"

echo
echo "== The challenger =="
scripts/faultproofs/challenger-up.sh || fail "op-challenger is not up"

echo
echo "== The attack =="
mnemonic="$(scripts/devnet/mnemonic.sh)"
SETTLED_DEVNET_MNEMONIC="$mnemonic" "$bin/l2-kona-game" -attack || fail "the wrong game was not created"

echo
echo "== The game =="
"$bin/l2-kona-game" -watch || fail "the wrong root did not lose"
echo "kona-game: ok"
