# Local L1

A proof-of-stake Ethereum network on one machine: one execution client, one beacon
node and one validator client with 64 validators. It starts from proof of stake at
genesis, with the same forks active as Ethereum mainnet. Why it is built this way is in
[docs/design/devnet.md](../../../docs/design/devnet.md); it runs on the devnet's
Kubernetes cluster ([infra/k8s/l1](../../k8s/l1/kustomization.yaml),
[docs/design/kubernetes.md](../../../docs/design/kubernetes.md)). This folder holds its
genesis settings, [values.env](values.env).

## Commands

| Command | What it does |
|---|---|
| `make l1-up` | Makes the genesis once, in the cluster, by a Job, then starts geth, the beacon node and the validator client |
| `make l1-check` | Shows that both layers answer, advance and agree, and prints the finality status |
| `make k8s-l1-check` | `l1-check`, then finality, a blob transaction, every pod unprivileged, another namespace refused, and the chain going on after every pod is deleted |
| `make l1-blob-check` | Sends one blob transaction and waits until it is included with blob gas used |
| `make l1-logs` | Follows the logs of all three |
| `make l1-reset` | Deletes the L1 and its volumes, for a new genesis |

The L2, the vault and the ledger belong to this L1: `make reset` deletes them with it.

## Endpoints

| Endpoint | Address |
|---|---|
| Execution JSON-RPC | `http://127.0.0.1:8545` |
| Execution WebSocket | `ws://127.0.0.1:8546` |
| Beacon API | `http://127.0.0.1:4000` |

Every port is bound to `127.0.0.1`, through the cluster's node. Metrics (geth 6060,
beacon 5054, validator 5064) are reached by Prometheus only, and the engine API between
geth and the beacon node by the beacon node only, each by a network policy.

The genesis is made by `ethpandaops/ethereum-genesis-generator:6.2.9`, pinned by digest,
from [values.env](values.env). The validator keys come from the generator's public test
mnemonic. They exist only on this network and must never hold value anywhere else.
