# Drill: the verifier rebuilt from the L1

`make drill-verifier-rebuild`
([scripts/drills/verifier-rebuild.sh](../../scripts/drills/verifier-rebuild.sh)).

## The incident

The verifier is the devnet's independent copy of the L2: the deposit indexer, the vault
exporter and the proposer read it. Its data can be lost (a disk, a bad upgrade), and the
peer it takes new blocks from, the sequencer, may be the thing in question. The L2 is
defined by the L1: a node with nothing but the L1 and the rollup's genesis must rebuild
the same chain, block for block.

## What the drill shows

| Step | Shown by |
|---|---|
| Before | The sequencer's safe head and its hash, the target |
| What reads the verifier, stopped | The deposit indexer and the vault exporter are scaled to zero |
| Wiped, peer-to-peer off | Both of the verifier's volumes deleted; op-node started with `OP_NODE_P2P_DISABLE=true`; op-reth starts from the L2's genesis |
| Derived from the L1 | The verifier's safe head reaches the target; the block hash is the sequencer's at block 1, at half the target and at the target; its unsafe head never runs ahead of its safe head, since no block came from a peer |
| Peer-to-peer back | op-node started without the setting, the verifier within 5 blocks of the sequencer |
| The ledger | The indexer and the exporter started again; `bridge-check` reconciles the ledger with the chain; no alert left firing |

## Runbook

The verifier's data is gone or suspect, or its blocks differ from the sequencer's.

Look at:
- `make l2-check`: does the verifier agree with the sequencer.
- The logs of `verifier-op-node` and `verifier-op-reth`.

Do:
- First take what reads the verifier off it: `deposit-indexer` (in `settled-bridge`)
  and `vault-exporter` (in `settled-obs`), scaled to zero. A rebuilt node starts from
  genesis, and the indexer would read its shorter chain as a reorganisation of blocks it
  already holds final.
- Scale `verifier-op-node` and `verifier-op-reth` to zero, delete their volumes
  (`data-verifier-op-node-0`, `data-verifier-op-reth-0`), and scale them back to one.
  To trust the L1 alone, set `OP_NODE_P2P_DISABLE=true` on `verifier-op-node` first and
  remove it once the verifier has caught up.
- When its safe head has passed the indexer's last block, start the indexer and the
  exporter again and run `make bridge-check`.
- The beacon node keeps blobs for 4096 epochs, about 4.5 days at 3 s slots. A rebuild
  from the L2's genesis needs every batch since it, so an older devnet needs the blobs
  from an archive, or the L2 made again.

## Post-mortem

From the drill's run in CI, [e2e run 46488628656](https://github.com/WebOleg/settled/actions/runs/46488628656) on 2026-11-30, and the same day on a long-lived devnet.

| Time | What happened |
|---|---|
| 0 s | The deposit indexer and the vault exporter stopped; the verifier's volumes deleted; started from the L2's genesis with peer-to-peer off |
| 15 s | Its safe head reaches the sequencer's at the start, block 1222, every block derived from the L1; the hashes match at blocks 1, 611 and 1222 |
| then | Peer-to-peer back; the indexer and the exporter started again; the ledger reconciled with the chain to the wei; no alert left firing |

On the long-lived devnet, 47,470 blocks were derived again in 120 s, the hashes matching
at blocks 1, 23,735 and 47,470.

- Impact: the deposit indexer did not credit new deposits while it was stopped (under a
  minute in CI); nothing it had credited changed.
- What the drill found:
  - Its check that the verifier caught up with the sequencer, once peer-to-peer was
    back, did arithmetic on a head that was not read yet and passed without checking.
    It now reads both heads, requires both to be numbers and only then compares them.
  - Right after a rebuild the verifier's finalized head is 0 until op-node next polls
    the L1's finality, every 6.4 minutes; the proposer, which reads the verifier, and
    `make l2-fork-check` waited until then.
- Follow-up: none open.
