# Local L2

The devnet L2. The sequencer: op-reth executes blocks, op-node builds them every 2 s,
follows the L1 and drives op-reth through the engine API, and op-batcher posts the
blocks to the L1 as blobs, from which they become safe. The verifier: a second op-reth
and op-node that derive the chain from the L1 and take new blocks from the sequencer
over peer-to-peer. The proposer: op-proposer posts the verifier's view of the chain to
the L1 as dispute games, which withdrawals are proven against. Why it is built this
way is in the [sequencer](../../../docs/design/devnet.md#l2-sequencer),
[batcher](../../../docs/design/devnet.md#l2-batcher),
[verifier](../../../docs/design/devnet.md#l2-verifier) and
[proposer](../../../docs/design/devnet.md#l2-proposer) sections of the design; it runs on
the devnet's Kubernetes cluster ([infra/k8s/l2](../../k8s/l2/kustomization.yaml),
[docs/design/kubernetes.md](../../../docs/design/kubernetes.md#the-l2)).

It needs the running L1 (`make l1-up`) and the role keys (`make l2-keys`).

## Commands

| Command | What it does |
|---|---|
| `make l2-up` | Tops up the role accounts on the L1, makes once the engine API secrets and node keys, deploys the contracts once by a Job, then starts the six parts |
| `make l2-verify` | Checks the deployed contracts on the L1: owners, operators, parameters |
| `make l2-check` | Shows that the L2 answers, advances every 2 s and follows the L1; that the safe head advances; that the batches on the L1 are blob transactions to the batch inbox; that op-reth and op-node agree; and that the verifier is connected to the sequencer by the expected peer IDs, catches up, and has the same block hashes and state roots |
| `make k8s-l2-check` | `l2-check`, then every pod unprivileged and another namespace refused |
| `make l2-games` | Waits up to 15 minutes for the first dispute game, then checks the recent games against super roots recomputed from the verifier |
| `make l2-deposit` | Deposits 1 ETH from the devnet user on the L1 to the L2 and checks every wei on both sides |
| `make l2-withdraw` | Withdraws 0.1 ETH from the L2 to the L1: start, prove, finalize, refuse a replay; every wei checked |
| `make l2-logs` | Follows the logs of all six |
| `make l2-reset` | Deletes the L2, its chain data, the vault record and the ledger; role keys are kept |

## Endpoints

| Endpoint | Address |
|---|---|
| L2 execution JSON-RPC | `http://127.0.0.1:18545` |
| L2 execution WebSocket | `ws://127.0.0.1:18546` |
| op-node RPC | `http://127.0.0.1:19545` |
| Verifier execution JSON-RPC | `http://127.0.0.1:28545` |
| Verifier execution WebSocket | `ws://127.0.0.1:28546` |
| Verifier op-node RPC | `http://127.0.0.1:29545` |

Every port is bound to `127.0.0.1`, through the cluster's node. Metrics are reached by
Prometheus only; the engine APIs and the peer-to-peer port 9222 of both op-nodes stay
between the pods a network policy names.

## Files

| Path | Content |
|---|---|
| `.devnet/l2/keys` | The role keys from `make l2-keys`, mode 600; each in the Secret of the one workload that signs with it |
| `.devnet/l2/deployer` | The intent, and the deployment's `rollup.json`, L1 addresses and L1 genesis hash, copied from the cluster for the tools on this machine |
| `.devnet/l2/sequencer`, `.devnet/l2/verifier` | Each pair's engine API secret and each op-node's node key (mode 600), its peer ID, and the L1 chain config op-node takes |
