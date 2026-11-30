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
| The verifier's op-reth, then its op-node | Each reports the new version; the verifier is back within 5 blocks of the sequencer, its safe head past where it was, and a block both hold has the same hash |
| The sequencer's op-reth, then its op-node | Each reports the new version; how long the sequencer made no block; the verifier in step with it again, hash for hash |

After:

| Check | Shown by |
|---|---|
| Every node on the release | Each StatefulSet runs the image the manifests pin, as the internal registry holds it |
| The L2 as before | `make l2-check`; then, in `make e2e`, the deposit and withdrawal checks, the drills and the Karst activation |

A running L2 never moves back to an older release: `L2_RELEASE=previous` is refused for
an L2 that already runs.
