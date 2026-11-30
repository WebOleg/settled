# Karst: a hard fork scheduled on a running L2

Karst is the OP Stack's network upgrade 19 ([spec](https://specs.optimism.io/protocol/karst/overview.html)):
the L2 Contract Manager, which upgrades the L2's system contracts through upgrade
transactions applied during derivation, a subset of the Osaka EIPs on the L2, and a
lower input limit for the `bn256Pairing` precompile. Its minimum versions are op-node
v1.19.1 and op-reth v2.3.3; the devnet runs op-node v1.21.0 and op-reth v2.10.0.

Every fork before Karst is active from the L2's genesis. Karst is not: the intent asks
op-deployer to schedule it 1200 s after genesis (`l2GenesisKarstTimeOffset`,
[internal/l2intent](../../internal/l2intent/l2intent.go)), so the chain runs without
it first and the fork activates on a running chain, at a block known in advance.
`make l2-fork-check` ([cmd/l2-fork-check](../../cmd/l2-fork-check/main.go)) shows it.

## Checklist

Before activation:

| Check | How |
|---|---|
| Every node runs a version that knows the fork | op-node v1.21.0 and op-reth v2.10.0, at or above Karst's minimum versions; the pinned images in [infra/k8s/l2](../../infra/k8s/l2/kustomization.yaml) |
| op-node and op-reth activate it at the same time | `karst_time` in `rollup.json` equals `karstTime` in `genesis.json`; `l2-fork-check` refuses otherwise |
| The fork is scheduled, not active already | `karst_time` is later than the L2's genesis; `l2-fork-check` refuses otherwise |
| The activation block is known | `(karst_time - genesis time) / 2 s` blocks after genesis; `l2-fork-check` prints it |
| Nothing depends on the old rules | The L1's respected game type and the vault do not change with the fork; Karst's change of respected game type is an L1 contracts upgrade, which this devnet does not make |

At activation:

| Watch | Where |
|---|---|
| The sequencer goes on making blocks | [L2BlocksStalled](../runbooks.md#l2blocksstalled) does not fire |
| The verifier follows | [VerifierBehind](../runbooks.md#verifierbehind) does not fire |
| Batches still reach the L1 | [BatchesNotReachingL1](../runbooks.md#batchesnotreachingl1) does not fire |

After activation, shown by `make l2-fork-check` once the activation block is final:

| Check | Shown by |
|---|---|
| Both nodes forked together | The sequencer and the verifier hold the same blocks K-1, K and K+1; the verifier derived K from the L1 and holds it final |
| The upgrade ran | Block K carries the upgrade transactions after the L1 attributes deposit |
| The upgrade's gas was one block's | K's gas limit is the system's plus the upgrade's gas; K+1's is the system's again |
| The system contracts were upgraded | Each predeploy whose implementation (EIP-1967 slot) changed between K-1 and K, listed |
| The bridge did not notice | `make e2e` runs the deposit and the withdrawal checks across the activation, and `make bridge-check` after it |

If it goes wrong: a node that does not know the fork, or activates it at another time,
stops at or forks off at block K. Stop the batcher (`make alert-drill` shows how its
alerts fire), bring the node to a version and configuration that agree, and let it
derive again from the L1 ([the verifier rebuilt from the L1](../drills/verifier-rebuild.md)).

## The activation

From `make l2-fork-check` in CI, [e2e run 46488628656](https://github.com/WebOleg/settled/actions/runs/46488628656)
on 2026-11-30.

| Check | Result |
|---|---|
| Scheduled | L2 time 1796066226, 1200 s after genesis: block 600; op-node and op-reth agree |
| Both nodes | Blocks 599, 600 and 601 the same on the sequencer and the verifier; 600 at 2026-11-30T19:17:06Z, final on the verifier |
| Upgrade transactions | 31 deposits after the L1 attributes one in block 600 |
| Gas limit | 60,000,000, then 115,370,657 (+55,370,657 for the upgrade), then 60,000,000 again |
| System contracts | The L2 ProxyAdmin (`0x4200...0018`) and the ConditionalDeployer (`0x4200...002C`) on new implementations |
| The bridge | The deposit and the withdrawal checks ran across the activation; `bridge-check` reconciled the ledger after |
