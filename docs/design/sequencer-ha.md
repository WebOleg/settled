# The sequencer, highly available

One sequencer is one machine whose loss stops the chain: no block is made until it is
back. The devnet runs three, and op-conductor (v0.9.7) keeps exactly one of them
sequencing.

## The parts

| Part | Where | What it does |
|---|---|---|
| Three pairs | [infra/k8s/l2/sequencer.yaml](../../infra/k8s/l2/sequencer.yaml): StatefulSets `op-reth` and `op-node` of three replicas | Pair i is `op-reth-i` and `op-node-i`, with its own engine secret and node keys. Every `op-node` starts with sequencing stopped |
| Three conductors | [infra/k8s/l2/conductor.yaml](../../infra/k8s/l2/conductor.yaml): `op-conductor-0`, `-1`, `-2` | Raft servers. The leader's conductor starts sequencing on its `op-node`; every other conductor keeps its `op-node` stopped. Before `op-node` gossips a block it commits it to the raft log through its conductor |
| Peer-to-peer | ConfigMap `l2-peers`, written by [k8s-l2.sh](../../scripts/k8s/k8s-l2.sh) from the node keys | The three `op-node`s and the verifier gossip blocks; the three `op-reth`s gossip transactions with each other only, so a transaction sent to any reaches the leader |
| The batcher | [infra/k8s/l2/batcher.yaml](../../infra/k8s/l2/batcher.yaml) | Given all three pairs, it asks each `op-node` whether it sequences (`admin_sequencerActive`) and posts the active one's blocks |
| Forming the cluster | [scripts/lib/conductor.sh](../../scripts/lib/conductor.sh), run by `make l2-up` | Conductor 0 starts the cluster alone (`raft.bootstrap`); if no `op-node` sequences, `op-node-0` starts on its unsafe head; conductors 1 and 2 join as voters; all three are resumed. Then it checks: three voters, one leader, its `op-node` the one that sequences, blocks moving |

## Why no block is replaced

A new leader starts from the last block the raft log holds, which the old leader
committed before gossiping it. A block that was gossiped is therefore in the log, and a
block that is not in the log was never gossiped, so no node has it. The drill checks the
last blocks of the old leader on the new one and on the verifier
([sequencer-failover.md](../drills/sequencer-failover.md)).

## Security

| Concern | How it is handled |
|---|---|
| The conductors' API has no authentication (op-conductor's README says so) | No network policy lets anything reach port 8547 but the `op-node`s. Operators use it through `kubectl port-forward`, which needs the cluster's credentials |
| `op-node`'s admin API starts and stops sequencing | Port 9545 takes only the conductors, the batcher and this machine's node port |
| Three machines hold the sequencer key | They are one trust domain: the key is one Secret, and the pairs' engine secrets and node keys are one Secret too, each pod reading only its own path. A production network keeps the three in separate zones and the key in an HSM or KMS |
| op-conductor tolerates crashes, not lies | Raft assumes every member is honest; the three are one operator's |

## Upgrading

`make l2-upgrade` moves the sequencers one pair at a time behind a StatefulSet partition:
2, then 1, then 0. A pair whose conductor leads hands the lead over first
(`conductor_transferLeader`); its conductor is paused while it restarts and resumed once
its `op-node` has caught up. Blocks never stop ([node-release.md](../upgrades/node-release.md)).

## Watching it

ActiveSequencersNotOne pages when, for a minute, not exactly one of the three `op-node`s
sequences ([runbooks.md](../runbooks.md#activesequencersnotone)). op-conductor exports
no gauge of who leads, so the rule reads each `op-node`'s `sequencer_active`. A hand-over
leaves none for a few seconds, under the minute it is held for. An `op-node` that is
active but makes no block still counts as sequencing; L2BlocksStalled is the alert for
that, as it is with one sequencer.
