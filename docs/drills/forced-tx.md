# Drill: a transaction forced in through the L1

`make drill-forced-tx` ([scripts/drills/forced-tx.sh](../../scripts/drills/forced-tx.sh),
[cmd/l2-force](../../cmd/l2-force/main.go)).

## The incident

The sequencer is the only node that builds L2 blocks. If it does not take a user's
transactions, by fault or on purpose, the user cannot move their funds through it. The
OP Stack gives every user a way around it: a call to `OptimismPortal.depositTransaction`
on the L1 becomes a deposit transaction on the L2, which the sequencer must include
within the sequencing window and which every node derives from the L1 in any case. Sent
with no ETH, its `_value` is paid from the sender's own L2 balance: a transfer on the L2
that only the L1 has seen.

## What the drill shows

The devnet user moves 0.01 ETH of its L2 balance to a new address by that call alone,
and each step is checked exactly:

| Step | Shown by |
|---|---|
| The L1 call | `depositTransaction(to, 0.01 ETH, 100000 gas, false, "")` from the user, with no ETH, in an L1 block |
| Executed on the L2 | A deposit transaction (type `0x7e`) from the user to the new address, minting nothing, in one L2 block |
| Paid from the user's L2 balance | The new address holds exactly 0.01 ETH; the user holds exactly 0.01 ETH less, since a deposit buys its L2 gas on the L1 |
| Counted as the user's transaction | The user's L2 nonce rises by one in that block, for the deposit alone: the OP Stack counts a deposit as its sender's transaction. A deposit carries no signature and no node takes one over RPC; it reaches the L2 only from the L1 |
| Derived from the L1 | The block is safe on the verifier, which derives it from the L1 |

## Runbook

Users report transactions that never land, while the chain makes blocks
([L2BlocksStalled](../runbooks.md#l2blocksstalled) does not fire).

Look at:
- The sequencer's op-reth logs: is the transaction received, refused, or never seen.
- `make status`: the L2 advances; the verifier agrees with the sequencer.

Do:
- Tell the affected users the way around the sequencer: the same transfer, sent as a
  call to `OptimismPortal.depositTransaction` on the L1, from the same address, with no
  ETH and `_value` the amount. It runs on the L2 within the sequencing window whatever
  the sequencer does. A contract that calls the portal appears on the L2 under its
  aliased address.
- Find why the sequencer refuses: its transaction pool, its fee settings, its version.
