#!/usr/bin/env bash
# Drill: a transaction forced in through the L1 (docs/drills/forced-tx.md). A sequencer
# that does not take a user's transactions cannot keep the user's funds: the devnet user
# calls OptimismPortal.depositTransaction on the L1, which pays 0.01 ETH of its L2
# balance to a new address, and the L2 executes it, as every node derives it from the L1.
# cmd/l2-force does the work and checks each step; this script hands it the devnet
# mnemonic, without printing it.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
mnemonic="$(scripts/devnet/mnemonic.sh)"
SETTLED_DEVNET_MNEMONIC="$mnemonic" exec go run ./cmd/l2-force "$@"
