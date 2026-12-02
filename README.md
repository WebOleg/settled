# settled

A self-run OP Stack L2 with a bridge that moves money safely, operated the way a
production network is operated.

The project has two parts. The first runs the chain: a local L1 and an OP Stack L2
that are deployed, monitored, upgraded and broken on purpose, with a runbook and a
post-mortem for every failure. The second moves money across it: a Go service that
indexes both chains and records every movement in a double-entry ledger. Deposits are
credited only at finality, reorgs are undone by reversing entries, and each withdrawal
is paid once.

Everything runs on one machine and needs no cloud account.

## Status

All ten stages are done. A local proof-of-stake L1 runs, the L2 contracts are deployed
on it, the L2 sequencer produces blocks and the batcher posts them to the L1 as blobs,
so the L2 safe head follows the L1. A verifier node derives the same chain from the L1
and receives new blocks from the sequencer over peer-to-peer. The proposer posts the L2
state to the L1, every proposal is recomputed independently, and ETH moves both ways
with every wei accounted for. A dashboard answers whether the chain is healthy, every red
line is an alert with a runbook, a drill shows an alert fire and clear, and a load test
measures how many transfers a second the chain takes and how long until they are safe.
On the L2 a vault holds an exchange's funds: each withdrawal id is paid once, payments
at once stay within a rate limit, large ones wait in a queue the guardian can stop, and
every change of its rules waits in a timelock where a separate key can cancel it. Unit,
fuzz, invariant and symbolic tests check its invariants, and a written review lists
every finding. A double-entry ledger in PostgreSQL keeps the exchange's books: the
deposit indexer credits a deposit only once it is final and reverses what a
reorganisation removes; the withdrawal payer pays each withdrawal once through crashes,
reorganisations, fee rises and payers running at once, holding no key: a separate
signer signs only what the ledger holds, within its limits, with a key in a KMS that it
never leaves, and records every decision;
a payment made without the ledger waits in suspense until two operators explain it; and
the ledger equals what the vault on chain accounts for, to the wei.
All of it runs on a local Kubernetes cluster closed by default, which pulls every image
from its own registry and admits only images signed by the devnet's key, and CI builds
it from nothing and runs it end to end on every push to `main`.
The sequencer is three, kept to one leader by op-conductor's raft, so the chain goes on
when one is lost ([docs/design/sequencer-ha.md](docs/design/sequencer-ha.md)). Eight
incident drills break it on purpose in that run: an L2 transaction forced in through the
L1 past the sequencer, a wrong proposal blacklisted by the guardian in time, the verifier
rebuilt from the L1 alone, the leading sequencer's machine lost, a stopped batcher, a
stopped ledger, a wrong root posted by anyone in the permissionless dispute game, and a
true root disputed by anyone down to the VM's step on the L1, each with its runbook or
write-up ([docs/drills](docs/drills/README.md)). The L2 starts
on the node release before the current one and is upgraded to it while it runs, one
node at a time, and the Karst hard fork is scheduled after genesis and activates on the
running chain, each by a written checklist ([docs/upgrades](docs/upgrades/README.md)).
That game runs kona-client, the Rust fault-proof program, built here for the devnet's L1
and L2: op-challenger counters the wrong root until it loses, and defends the true one
down to `step()`, where the MIPS VM on the L1 executes kona-client's instruction
([docs/faultproofs](docs/faultproofs/README.md)). Notes on op-reth,
kona and proving with a zkVM, read from their code, link to the upstream files they
describe; one more says what the devnet does not run: a cloud from code, a second
chain, a faster end-to-end run ([docs/notes](docs/notes/README.md)).
This file describes only what exists and grows with the code.

The rules the code follows are in [ENGINEERING.md](ENGINEERING.md). The plan is in
[ROADMAP.md](ROADMAP.md).

## Quick start

```sh
make up
make status
make down
```

`make up` starts everything from any state: a fresh clone, a stopped devnet or a
running one. It makes or starts the local Kubernetes cluster, then in order starts and
checks the L1, creates the operator keys, funds them and deploys the L2 contracts once,
starts the L2, checks the contracts and the L2, including the verifier, then starts the
bridge and observability and checks them. Each step is idempotent and stops the run on
the first failure. Requires Docker, kubectl, curl, jq, bc, openssl and Go.

`make status` shows the services, the heads of both layers and the operator balances
without waiting. `make down` stops the cluster's node and keeps all data.
`make reset` deletes the cluster, and with it the chain data of both layers and the
deployment; the role keys
are kept, and the next `make up` builds a new devnet with the same operator
addresses. The deployment records the L1 it was made on, and the L2 refuses to start
on any other L1.

The sections below are the parts `make up` runs, for working on one of them.

## Architecture

```mermaid
flowchart TB
  subgraph SEQ["L2 sequencer: chain 420420, 2 s blocks"]
    direction TB
    batcher["op-batcher"]
    node["op-node<br/>sequencer"]
    reth["op-reth"]
    node -- "engine API" --> reth
  end

  subgraph VER["L2 verifier: no role key"]
    direction TB
    vnode["op-node<br/>verifier"]
    vreth["op-reth"]
    vnode -- "engine API" --> vreth
  end

  proposer["op-proposer"]

  subgraph L1["L1: proof of stake, chain 3151908, 3 s slots"]
    direction LR
    vc["Lighthouse validator<br/>64 validators"]
    beacon["Lighthouse beacon node<br/>blobs, safe, finalized"]
    geth["geth<br/>execution"]
    vc --> beacon
    beacon -- "engine API" --> geth
  end

  batcher -- "reads new L2 blocks" --> reth
  node -. "signed new blocks, p2p" .-> vnode
  vreth -. "forwards transactions" .-> reth
  batcher == "batches as blob transactions" ==> geth
  node -- "L1 blocks, deposits" --> geth
  vnode == "L1 blocks and blobs: derives every safe block" ==> L1
  proposer -- "super roots" --> vnode
  proposer == "dispute games of finalized state" ==> geth
```

The sequencer builds a block every 2 s and gossips it, signed, to the verifier. The
batcher posts the new blocks to the L1 as blob transactions. Each op-node reads those
batches back from the L1, so a block moves through three states:

| State | Meaning | Comes from |
|---|---|---|
| unsafe | Built by the sequencer; the verifier has it from gossip | The sequencer alone |
| safe | Derived from a batch on the L1 | The L1; every node derives the same block |
| finalized | Its batch is in a finalized L1 block | L1 finality, two to three epochs (about 3 to 5 minutes here) |

Whenever the finalized L2 head has moved, at most once a minute, the proposer takes that
state from the verifier and posts it to the L1 as a dispute game. Withdrawals are proven against those games.

Security boundaries:

| What | Where it is reachable |
|---|---|
| JSON-RPC of geth, the beacon API, both op-reths and both op-nodes | `127.0.0.1` only |
| Engine APIs, peer-to-peer between the op-nodes | Between the pods a network policy names only |
| Sequencer key | The sequencer op-node only, from a Secret of its own |
| Batcher key | op-batcher only, from a Secret of its own |
| Proposer key | op-proposer only, from a Secret of its own |
| Deployer key | op-deployer only, from a Secret of its own, while the deploy Job runs |
| Admin, guardian, challenger and fee recipient keys | No service uses them; with game type 5 the guardian, not a challenger, removes a wrong game |

## Local L1

```sh
make l1-up
make l1-check
make l1-blob-check
```

A proof-of-stake L1 with geth and Lighthouse, started from its own genesis on the
cluster (`make k8s-up` first). Services, endpoints and files are described in
[infra/devnet/l1/README.md](infra/devnet/l1/README.md); the reasons behind the setup are
in [docs/design/devnet.md](docs/design/devnet.md).

## L2 operator keys and contracts

```sh
make l2-keys
make l2-up
make l2-verify
```

One key per operator role, kept in `.devnet/l2/keys` and readable only by its owner.
`l2-up` tops up the accounts that pay gas on the L1, deploys the L2 contracts once with
op-deployer, in the cluster, and starts the L2. `l2-verify`
reads the contracts on the L1 and the exported chain config, and checks every owner,
operator and parameter against the intent. The roles, the
key rules and the deployment choices are in
[docs/design/devnet.md](docs/design/devnet.md#l2-operator-roles-and-keys).

## Local L2

```sh
make l2-up
make l2-check
```

The L2 built from the deployment above: op-reth and op-node sequence blocks,
op-batcher posts them to the L1 as blobs, and a second op-reth and op-node verify them
from the L1. Services, endpoints and files are in
[infra/devnet/l2/README.md](infra/devnet/l2/README.md).

## Proposals and moving ETH

```sh
make l2-games
make l2-deposit
make l2-withdraw
```

`l2-games` checks the dispute games the proposer posts: each root claim is recomputed
from the verifier's execution client. `l2-deposit` moves 1 ETH from the L1 to the L2 and
`l2-withdraw` moves 0.1 ETH back, proven against a game and finalized on the L1; both
account for every wei on both sides, and a withdrawal cannot be paid twice. Why they work this way is in
[docs/design/devnet.md](docs/design/devnet.md#l2-proposer).

## Observability

```sh
make obs-check
```

Grafana at `http://127.0.0.1:3000` opens on six questions, each green or red: the L2
makes blocks, batches reach the L1, the verifier keeps up, proposals are made, the L1
finalizes, operators have funds; and four on the vault: it holds what it owes, its queue
is empty, it is open, it is watched. The details sit below, closed until needed. Each red
line is an alert rule in Prometheus (`http://127.0.0.1:9090`), sent to Alertmanager
(`http://127.0.0.1:9093`), with a runbook in [docs/runbooks.md](docs/runbooks.md).

```sh
make alert-drill
```

stops the batcher, shows its alert fire and reach Alertmanager, starts the batcher and
shows the alert clear.

```sh
make l2-load
```

sends 50 transfers a second to the L2 for two minutes and reports how many were
included, how fast, and how long until they were safe. Why it works this way is in
[docs/design/load.md](docs/design/load.md). What is collected and why is in
[docs/design/observability.md](docs/design/observability.md); the stack is in
[infra/observability/README.md](infra/observability/README.md).

## Kubernetes

```sh
make k8s-up
make k8s-check
```

starts the local Kubernetes cluster the whole devnet runs on, made by kind, every
namespace closed by default: the restricted Pod Security Standard enforced, all traffic
denied but DNS, and only images signed by the devnet's key admitted, from the cluster's
internal registry, which is the only one its node pulls from. Each image built here is
signed with its SBOM and build provenance; every other image is promoted into that
registry after its maker's signature or provenance is checked. The check tries to break
each rule and shows the cluster refuse; `make up` starts it first. How the devnet runs on it is in
[docs/design/kubernetes.md](docs/design/kubernetes.md).

```sh
make k8s-l1-check
make k8s-l2-check
```

show the L1 and the L2 on the cluster pass `l1-check` and `l2-check`, every pod
unprivileged and closed to the other namespaces, and the L1 going on after every pod is
deleted.

```sh
make e2e
```

runs the devnet end to end, as CI does on every push to `main`: `make up` on a new
cluster, the checks above, the ledger reconciled with the chain, a deposit, a withdrawal
and the drills; under an hour.

## Checks

```sh
make check
```

Requires gitleaks, shellcheck and Go. CI runs the same command on every push to `main`
and every pull request, with the same tool versions. What each check does is in
[ENGINEERING.md](ENGINEERING.md#local-checks).

## License

MIT. See [LICENSE](LICENSE).
