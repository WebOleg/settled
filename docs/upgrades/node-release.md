# A node release, upgraded on the running L2

`make l2-upgrade` ([scripts/upgrades/l2-node-upgrade.sh](../../scripts/upgrades/l2-node-upgrade.sh))
moves every node of the running L2 to the release the devnet's manifests pin: op-node
v1.21.0 and op-reth v2.10.0. `make e2e` starts the L2 on the release before it, op-node
v1.20.2 and op-reth v2.9.0 ([infra/k8s/l2-previous](../../infra/k8s/l2-previous/kustomization.yaml),
`L2_RELEASE=previous`), and upgrades it while the chain runs, before the bridge's checks,
the drills and the Karst fork run on it.

## Checklist

Before:

| Check | How |
|---|---|
| The new release is built by its makers from its release tag | `make check-vuln` checks each OP Stack image's SLSA provenance from `ethereum-optimism/optimism` at the release tag, and the promotion checks it again before the image enters the cluster's registry |
| It carries no known vulnerability with a fix | `make check-vuln`, Trivy, on both releases |
| It knows every fork the chain has or has scheduled | op-node v1.21.0 and op-reth v2.10.0 are above Karst's minimum versions, as v1.20.2 and v2.9.0 are |
| Its flags are the ones the manifests pass | The same manifests run both releases; a flag the new one dropped stops the node at the first step, the verifier, not the sequencer |
| The way back | op-node keeps no state the older release cannot read: it goes back by its image. op-reth may change its database between releases: it does not go back in place; a node is rebuilt from the L1 instead ([the verifier rebuilt](../drills/verifier-rebuild.md)) |

During, one node at a time, each checked before the next:

| Step | Shown by |
|---|---|
| The verifier's op-reth, then its op-node | Each reports the release its image is tagged with, waited for up to 600 s; the verifier is back within 5 blocks of the sequencer, its safe head past where it was, and a block both hold has the same hash |
| The three sequencers, pair 2, then 1, then 0 ([sequencer-ha.md](../design/sequencer-ha.md)) | The new spec applied behind a partition that holds every pod back, then lowered one pair at a time. A pair whose conductor leads hands the lead to another first, and its conductor is paused. The pair reports the release; its op-node catches up within 2 blocks of the one that sequences, with the verifier's hash at a recent block; its conductor is resumed. The sequencing op-node's blocks during the step show the chain never stopped; the verifier in step again |

After:

| Check | Shown by |
|---|---|
| Every node on the release | Each StatefulSet runs the image the manifests pin, as the internal registry holds it, and each node reports that release |
| The L2 as before | `make l2-check`; then, in `make e2e`, the deposit and withdrawal checks, the drills and the Karst activation |

## The upgrade

Before the sequencer had three pairs (see above), from `make l2-upgrade` in CI, [e2e run 46515134994](https://github.com/WebOleg/settled/actions/runs/46515134994)
on 2026-11-30, 98 s in all.

| Before | After |
|---|---|
| `op-reth/v2.9.0-72fcf947`, op-node `v1.20.2` on both nodes | `op-reth/v2.10.0-65e80332`, op-node `v1.21.0` on both nodes |

| Step | Ready after | The sequencer made no block for | The verifier in step |
|---|---|---|---|
| The verifier's op-reth | 4 s | | 3 s later, block 348 the same on both |
| The verifier's op-node | 3 s | | 9 s later, block 354 |
| The sequencer's op-reth | 3 s | 6 s | at once, block 357 |
| The sequencer's op-node | 2 s | 7 s | 27 s later, block 372 |

`make l2-check` passed after it; the deposit and withdrawal checks, the drills and the
Karst activation then ran on the upgraded nodes. In that run each step read the
upgraded node's version as soon as its pod was ready, before its RPC answered, and
logged it empty; the release was shown only after the last step, for every node. A step
now waits for the node to report its release, and fails if it does not.

A running L2 never moves back to an older release: `L2_RELEASE=previous` is refused for
an L2 that already runs.
