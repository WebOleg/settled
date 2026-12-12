# Incident drills

Each drill breaks the devnet on purpose, the way a real incident would, and shows it
detected and repaired by the steps of its runbook. Every drill is a `make` target, runs
in CI as part of `make e2e` on every push to `main`, and has a page here with its
runbook (what the incident is, how it shows, what to look at and what to do) and the
post-mortem of a run: its timeline, its impact, what it found and what follows.

| Drill | Target | The incident |
|---|---|---|
| [A transaction forced in through the L1](forced-tx.md) | `make drill-forced-tx` | The sequencer does not take a user's transactions |
| [A wrong proposal, blacklisted](bad-proposal.md) | `make drill-bad-proposal` | The proposer's key posts a wrong state root to the L1 |
| [The verifier rebuilt from the L1](verifier-rebuild.md) | `make drill-verifier-rebuild` | The verifier's data is lost, and peer-to-peer cannot be trusted |
| [A stopped batcher](batcher-stopped.md) | `make alert-drill` | No batch reaches the L1 |
| [A stopped ledger](ledger-down.md) | `make bridge-drill` | The ledger's PostgreSQL is down |
| [The leading sequencer lost](sequencer-failover.md) | `make drill-sequencer-failover` | The leader's op-node, op-reth and conductor killed at once |
| [A wrong root in the permissionless game](../faultproofs/game.md) | `make drill-kona-game` | Anyone posts a wrong super root, with a bond, in the kona dispute game |
| [A true root disputed to the VM](../faultproofs/game.md#down-to-the-vms-step) | `make drill-kona-step` | Anyone disputes a true super root and keeps answering, down to the last level |

## What the first runs found

The drills' first runs, on a long-lived devnet and in CI, found seven faults before
they could hide one, each fixed in its own commit:

| Found | Fixed |
|---|---|
| A deposit raises its sender's L2 nonce; the forced transaction's check expected it not to move | The check asserts the nonce rises by one, in the deposit's block |
| The verifier rebuild's catch-up check passed on a head not read yet | Both heads read and checked as numbers before they are compared |
| In CI neither op-node started: given no bootnode, op-node resolves OP Mainnet's at start, discovery off or not, and one host name did not resolve | Both op-nodes get an empty bootnode list ([devnet.md](../design/devnet.md)) |
| In CI the verifier rebuild stopped as peer-to-peer came back: the rollout deleted the verifier's restarting pod after the controller had already removed it, and took the NotFound for a failure | A pod already gone is no error (`--ignore-not-found`) |
| In CI the true-root dispute found another game at the index it had read before creating its own: another game had been created in between | The drill finds its game by type, root and creator from that index on |
| In CI the upgrade compared a block through the op-reth Service, which spreads calls over the three sequencers, and reached the one just restarted before it held the block | The comparison asks again for up to 30 s; two different hashes that long still fail |
| In CI the conductor cluster, just bootstrapped, had no leader yet when it was first asked, and the L2 did not come up | The leader is asked again for up to 60 s, and the leader's `op-node` given as long to be the one sequencing |

The same runs found admission starting the image policies before all of
policy-controller's webhooks could be reached; it now waits for all four.
