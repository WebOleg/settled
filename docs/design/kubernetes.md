# Design: the devnet on Kubernetes

The devnet runs on a local Kubernetes cluster: the L1, the L2, the bridge and
observability, each in a namespace of its own, the same way on a Mac and on a CI runner.
`make up` makes the cluster and starts every part in order; `make down` stops its node
and keeps every volume. This document describes how.

## The cluster

The cluster is made by kind ([infra/k8s/kind.yaml](../../infra/k8s/kind.yaml)), which
runs Kubernetes nodes as Docker containers, the same way on a Mac and on a CI runner.
One node, its image pinned by digest: `kindest/node:v1.37.0`, the image kind v0.33.0
was released with. The API server listens on 127.0.0.1 only.

The node pulls Docker Hub's images through a pull-through cache, as kind's documentation
on local registries sets one up ([registry.sh](../../scripts/k8s/registry.sh)): a
registry container with no port on this machine, keeping what it fetched in a volume
that outlives the cluster. A second cache does the same for Google's Artifact Registry
(`us-docker.pkg.dev`), where the OP Stack's images are, as its own role on the egress
proxy, which lets it reach that registry and nothing else. It sits on a Docker network with no way out, which the node
joins to reach it, and reaches Docker Hub only through the egress proxy
([egress.md](egress.md)). Each image is fetched
from Docker Hub once, with its digest unchanged, and a cluster made again pulls it from
the cache. As an organisation's clusters see only its internal registry, the node pulls
Docker Hub's images from the cache only, never from Docker Hub itself, and nothing from
any other registry: an image comes in through a cache or not at all, and a cache that
is down fails the pull instead of letting the node fetch from the internet. The node
itself reaches nothing on the internet: at every start, before containerd and the
kubelet, a systemd unit on it ([settled-egress.sh](../../infra/k8s/node/settled-egress.sh))
refuses what leaves it, or passes through it from a pod, for an address outside the
private and local ranges ([node-egress.sh](../../scripts/k8s/node-egress.sh) installs
it at `make k8s-up`).
`make check-k8s` refuses a manifest whose image comes from a registry no cache fronts.
Without the cache,
the L1's four images once took 38 minutes to pull into a new cluster, with nothing in
the logs: Docker Hub was not limiting this address, the connection stalled.

kind, kustomize and kubeconform are pinned in [tools/go.mod](../../tools/go.mod), their
sums checked by Go against `tools/go.sum`, and built into `.devnet/bin`
([scripts/lib/k8s.sh](../../scripts/lib/k8s.sh)): the same versions on every machine and
in CI, with nothing installed by hand. `kubectl` runs only with the devnet's context,
`kind-settled`.

## Every namespace starts closed

| Rule | How |
|---|---|
| Restricted Pod Security everywhere | The API server's admission configuration ([policies/admission.yaml](../../infra/k8s/policies/admission.yaml)) enforces the restricted Pod Security Standard on every namespace that does not say otherwise, as the Kubernetes tutorial on cluster-level Pod Security sets it up on kind; only `kube-system` and kind's storage provisioner are exempt. Each of the devnet's namespaces also labels itself to enforce, audit and warn on it, pinned to v1.37. Restricted means no root, no privilege escalation, every capability dropped, the runtime's seccomp profile, no host namespaces, ports or paths. |
| No traffic by default | Each namespace has a network policy that denies all traffic in and out, and one that allows DNS to the cluster's DNS only ([network-policies.yaml](../../infra/k8s/base/network-policies.yaml)). A workload that needs a connection gets a policy naming both ends and the port. kind enforces network policies with kube-network-policies. |
| One namespace per part | `settled-l1`, `settled-l2`, `settled-bridge`, `settled-obs` ([namespaces.yaml](../../infra/k8s/base/namespaces.yaml)). |

## The L1

The local L1 ([infra/k8s/l1](../../infra/k8s/l1/kustomization.yaml)) runs
from the same pinned images and the same genesis settings
([values.env](../../infra/devnet/l1/values.env), loaded as a ConfigMap):

| Part | How |
|---|---|
| Genesis | A Job runs ethereum-genesis-generator once, in the cluster, into a volume of its own: the execution and consensus genesis, the JWT secret, the 64 validator keystores of the generator's public test mnemonic, then a mark that it is complete. The clients wait for the mark; run again, the Job finds it and changes nothing. |
| geth, beacon node, validator client | StatefulSets, one replica each, each with its volume; geth initialises its database from the genesis before it starts. The validator client keeps its slashing protection database next to its keystores and is the only one that mounts the genesis volume writable. One replica only, ever: two clients with the same keys would sign twice. |
| Unprivileged | Every container runs as user 10001, with a read-only root file system, every capability dropped and the runtime's seccomp profile; what a client writes goes to its volume or to `/tmp`, an empty volume. |
| Connections | The beacon node reaches geth's engine API, the validator client the beacon node's API, and nothing else is open between pods. This machine reaches JSON-RPC and the beacon API through the node's published ports; that traffic arrives from the Docker network's gateway, outside the cluster, so a policy lets it in from outside the cluster only (every address but the pods', `10.244.0.0/16`, pinned in [kind.yaml](../../infra/k8s/kind.yaml)), to those ports only. The kubelet's probes come from the pod's own node, which network policies always allow. |
| Ports | The services this machine reaches are published through node ports on `127.0.0.1` only, on the devnet's own ports: `8545`, `8546`, `4000` ([kind.yaml](../../infra/k8s/kind.yaml)). |

Workloads are held to more than the restricted standard asks, by
[cmd/k8s-lint](../../cmd/k8s-lint/main.go) in `make check`: every image pinned by
digest, a read-only root file system and no service account token unless the workload
states why in an annotation (`settled/writable-root`, `settled/service-account-token`),
CPU and memory requested and memory limited, no host path, and no variables for the
namespace's services (`enableServiceLinks: false`): Kubernetes would set `GETH_PORT`
for the service `geth`, and geth reads it as its own `--port`.

## The L2

The devnet L2 ([infra/k8s/l2](../../infra/k8s/l2/kustomization.yaml)) runs
from the same pinned images, on the cluster's L1, made by
[k8s-l2.sh](../../scripts/k8s/k8s-l2.sh):

| Part | How |
|---|---|
| Deployment | A Job runs op-deployer once, in the cluster, against the cluster's geth, from the intent `cmd/l2-intent` writes and with the deployer's key; its contracts are the ones built into the image, so it fetches nothing. It writes the deployment into a volume of its own (`genesis.json` is 9.5 MB, more than a ConfigMap holds), then a mark that it is complete; run again, it finds the mark and deploys nothing. `rollup.json`, the L1 addresses and the L1's genesis hash are kept as the ConfigMap `l2-deployment`; a deployment made on an L1 since made again is refused. |
| Sequencer, verifier | op-reth and op-node as StatefulSets of one replica each, each with its volume; op-reth waits for the deployment's mark and starts from its `genesis.json`, read-only. The verifier's op-node dials the sequencer's as its one static peer, by the peer ID its node key gives, and derives the chain from the L1 itself. |
| Batcher, proposer | StatefulSets of one replica, ever: two on one key would race for its nonces. The proposer reads its roots from the verifier, not from the sequencer. |
| Keys and secrets | Each role key is in a Secret of its own, read by the one workload that signs with it: the deployer's by the Job, the sequencer's by the sequencer's op-node, the batcher's and the proposer's by theirs. Each pair's engine API secret and each op-node's node key are made once for this cluster's L2 (`.devnet/k8s/l2`, mode 600). |
| Unprivileged | Every container runs as user 10001, with a read-only root file system, every capability dropped and the runtime's seccomp profile, though the images default to root. |
| Connections | Each one names both ends and the port: the rollup nodes and the batcher, the proposer and the deploy Job to geth's JSON-RPC, the rollup nodes to the beacon node's API, which the L1's own policies let in from those pods only; within the L2, the engine API from its op-node only. This machine reaches JSON-RPC and op-node's API through node ports, `127.0.0.1:18545`, `19545`, `28545`, `29545`. |

## The bridge and observability

The bridge ([infra/k8s/bridge](../../infra/k8s/bridge/kustomization.yaml)) and
observability ([infra/k8s/observability](../../infra/k8s/observability/kustomization.yaml))
run as StatefulSets of one replica each, started by
[k8s-bridge.sh](../../scripts/k8s/k8s-bridge.sh) and [k8s-obs.sh](../../scripts/k8s/k8s-obs.sh):

| Part | How |
|---|---|
| Ledger | PostgreSQL in its own volume, as the image's own user; migrated from this machine on `127.0.0.1:15432` by `ledger-migrate`, which gives each service a login of its own. |
| kms-dev, the signer, the payer, the indexer | Each reads its passwords, access keys and certificates from a Secret of its own, made from `.devnet/bridge`; the vault's deployment record, without keys, from the ConfigMap `vault-record`. kms-dev's API is reached by the signer, and by its admin on `127.0.0.1:14599`; the signer by the payer, over TLS with its client certificate; the L2 by the payer (the sequencer) and the indexer (the verifier). |
| Observability | Prometheus, Alertmanager and Grafana read `infra/observability` as ConfigMaps; a part whose configuration changed is started again. Prometheus reaches each metrics port of the devnet, which a policy on the other side lets it in to; Grafana, Prometheus and Alertmanager are on `127.0.0.1:3000`, `9090`, `9093`. |
| Images built here | kms-dev, the deposit indexer, the withdrawal signer and payer and the vault exporter are built on the builder behind the egress proxy and pushed to the cluster's own registry, `settled-registry-local`, on the closed network, which the builder reaches directly ([buildkitd.toml](../../infra/egress/buildkitd.toml)) and the node pulls from. A manifest names such an image without a digest, since each build has its own; the script that applies it pins it by the digest it was pushed with, and holds the result to every rule of `cmd/k8s-lint`, the digest rule included, before it applies it. |

The OP Stack's images carry a signed SLSA provenance, which `make check-vuln` checks for
each of them: built and signed by the image workflows of `ethereum-optimism/factory` at
a commit, called from `ethereum-optimism/optimism` at the release tag of that image and
version, both in the signing certificate and in the provenance.

## Shown by

| Rule | Shown by |
|---|---|
| Each manifest is valid for Kubernetes 1.37, strictly, against schemas pinned to a commit | `make check-k8s` (kubeconform) |
| Each manifest holds to the rules above; each breach is named | `make check-k8s` ([cmd/k8s-lint](../../cmd/k8s-lint/main.go)), and its tests: one per rule |
| The cluster runs the pinned node image and Kubernetes version | `make k8s-up` |
| The node refuses the internet, still pulls through the cache, and stays closed after a restart | `make k8s-check`; the step that closed it restarted the node |
| A cluster made again pulls the L1's images from the cache, which holds each of them | `make k8s-up`, then the cache's catalog |
| With the cache stopped, the node cannot pull an image from Docker Hub; an image from another registry is refused at the node and by `make check-k8s` | the step that made the cache the only way in, and `cmd/k8s-lint`'s tests |
| A privileged pod and a pod that may run as root are refused, in each namespace and in a new one with no label; a restricted pod is admitted | `make k8s-check` |
| Two pods in one namespace cannot reach each other until a policy names both ends and the port; then they can, by name; a pod in another namespace still cannot | `make k8s-check` |
| The L1 on the cluster passes `l1-check`, finalizes, includes a blob transaction, and every pod runs unprivileged | `make k8s-l1-check` |
| Every L1 pod deleted, the chain goes on from its volumes, its genesis kept | `make k8s-l1-check` |
| The L2 on the cluster passes `l2-check` on the cluster's L1: blocks, blobs on the L1, the verifier's peer IDs, chain and state | `make k8s-l2-check` |
| Every L2 pod runs unprivileged; a pod in another namespace, let out on 8545 by its own policy, is refused by op-reth's | `make k8s-l2-check` |
| Each OP Stack image was built by OP Labs' image workflows from its release tag | `make check-vuln` |
| The bridge and observability start on the cluster, every image built here pinned by the digest it was pushed with, every target scraped, every panel with data | `make bridge-up`, `make obs-up`, `make obs-check` |
| A deposit is credited once final, a withdrawal paid and settled, the ledger reconciled with the chain to the wei | `make deposit-check`, `make withdrawal-check`, `make bridge-check` |
| All of it, from nothing on a new cluster, on every push to `main` | `make e2e`, in CI ([e2e.yml](../../.github/workflows/e2e.yml)) |
| This machine reaches JSON-RPC and the beacon API; a pod in another namespace, let out on 8545 by its own policy, is refused by geth's | `make k8s-l1-check` |

## Known limits

| Limit | Why it is accepted here |
|---|---|
| One node. | The devnet's parts need no spreading across nodes to be shown; a production cluster has several, across zones, and the manifests do not assume one. |
| Some images are trusted by their digest alone. | Their makers (geth, Lighthouse, PostgreSQL, Grafana, Prometheus, kind, Docker's official images) do not sign them with cosign. `make check-vuln` checks the signatures of Trivy, Foundry and distroless and the provenance of the OP Stack's images. Every image is scanned for vulnerabilities ([ENGINEERING.md](../../ENGINEERING.md)). |
| The node image carries known vulnerabilities. | kind v0.33.0, kind's newest release, pins `kindest/node:v1.37.0`, and no newer node image exists; each CRITICAL is accepted in [security/vuln-exceptions.json](../../security/vuln-exceptions.json) until a date, since the node runs only this machine's cluster. |
| Secrets come from `.devnet` files. | On the devnet the scripts that make them already exist; a production cluster takes them from a secret manager (External Secrets, Vault), so none is in git or in a manifest. |
