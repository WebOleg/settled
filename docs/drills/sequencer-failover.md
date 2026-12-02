# The leading sequencer lost

`make drill-sequencer-failover` ([scripts/drills/sequencer-failover.sh](../../scripts/drills/sequencer-failover.sh)).
The design is in [docs/design/sequencer-ha.md](../design/sequencer-ha.md).

## What happens

The machine of the sequencer that leads is lost: its `op-node`, its `op-reth` and its
conductor stop at once, with no chance to hand anything over.

## What should happen

| Step | Expected |
|---|---|
| Lead | The two other conductors elect a leader within seconds; its conductor starts its `op-node` on the last block in the raft log |
| Blocks | Blocks continue past the last one the lost leader made |
| No reorg | The lost leader's last blocks are the same on the new leader and on the verifier |
| Verifier | Follows the new leader over peer-to-peer |
| Batcher | Finds the new active sequencer; the safe head moves past the lost leader's last block |

## Runbook

| Step | Action | Check |
|---|---|---|
| 1. Who leads | `conductor_leader` on each conductor (`scripts/lib/conductor.sh`) | Exactly one `true` |
| 2. Who sequences | `admin_sequencerActive` on each `op-node` | Exactly one `true`, the leader's |
| 3. The lost pair back | Its pods restart; its conductor starts paused | `conductor_paused` is `true`: it does not act yet |
| 4. Caught up | Its `op-node`'s unsafe head within 2 blocks of the leader's | The same hash at a recent height |
| 5. Resume | `conductor_resume` on its conductor | Three voters, one leader, blocks moving (`conductor_form`) |
| If two are lost | No majority: no leader, no blocks. Pause every conductor; choose the most advanced `op-node`; `conductor_overrideLeader` on its conductor and `admin_startSequencer` on it; form the cluster again | op-conductor's own runbook, "Disaster recovery" |

Do not start sequencing by hand on a second `op-node` while a leader sequences: two
sequencers on one key make two chains.

## Runs

On the devnet on this machine, made from nothing as CI makes it (`make reset`,
`L2_RELEASE=previous make up`, `make l2-upgrade`, then this drill):

| Run | Lead moved | Blocks again | Safe head past the old leader's last block | Replaced blocks |
|---|---|---|---|---|
| A devnet upgraded in place earlier | 5 s | 5 s | 8 s | none |
| A devnet made from nothing, upgraded pair by pair | 4 s | 4 s | 20 s | none |

The upgrade before the second run handed the lead from conductor 0 to conductor 1 in
3 s; each pair was back and caught up in 10 to 22 s, the leading `op-node` making blocks
throughout.

## What the first runs found

| Found | Fixed |
|---|---|
| Every `op-reth` stopped at start: it reads its node key as exactly 64 hex characters, and `openssl rand -hex` adds a newline | The keys are written without one; a key file from before is rewritten to the same key |
| `make obs-check` still counted one sequencer: 14 targets and 12 jobs | Each `op-reth`, `op-node` and conductor is a target: 21 targets, 13 jobs |
| The upgrade compared a block the restarted `op-node` had just received with the verifier, which had not received it yet | The check waits up to 30 s for the verifier's copy |
| All three conductors seemed to lead. `kubectl port-forward` ran inside a shell that was killed while kubectl lived on: 139 forwards piled up, and a call given a local port one of them still held reached that forward's pod, not its own | kubectl runs on its own and is stopped after each call; it picks the local port and reports it. The drill's run ends with no forward left |
| An upgrade stopped midway left a conductor paused | `make l2-upgrade` on sequencers already on the release forms the cluster again |
