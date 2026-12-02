# What this devnet does not run

Three things a production network needs that this repository does not do, and what in it
each would build on. None of it is code here; it is written down so that it is not
mistaken for something the devnet shows.

## A cloud, from code

The devnet is one machine: a single-node kind cluster
([infra/k8s/kind.yaml](../../infra/k8s/kind.yaml)). There is no Terraform or other
infrastructure code, no cloud account and no managed cluster.

What carries over as it is:

| Here | In a cloud |
|---|---|
| Kustomize manifests per part, one namespace each, default-deny network policies | The same manifests on a managed cluster; storage classes and node pools change |
| Images pinned by digest, signed, admitted only through the policy controller | The same policies on the managed cluster's admission |
| The payer's key in kms-dev, which speaks the part of the AWS KMS API the payer uses ([kms-dev.md](../design/kms-dev.md)) | AWS KMS itself, the key in its HSM; the payer's code does not change |
| Three sequencer pairs on one node ([sequencer-ha.md](../design/sequencer-ha.md)) | One pair per availability zone, kept apart by pod anti-affinity, so a zone lost leaves two of three conductors to elect |

What would be new: the code for the network, the cluster, the node pools, the KMS keys and
their policies, the secrets store the devnet's `.devnet` files stand in for, and the
state of all of it kept remotely and changed through review.

## More than one chain

The devnet runs one L2 on one L1. The deployment is already of the kind several chains
share: the superchain contracts (`SuperchainConfig`, its guardian and its admin) are
separate from the chain's own, and the dispute game types it registers (5, and 9 for
kona) prove super roots, which commit to the state of several chains at once for
interop. Every metric carries a `chain` label, and the dashboard and the alerts select
on it.

Per chain, a second L2 would need its own genesis and `rollup.json`, its own role keys,
its sequencer pairs and conductors, batcher, proposer and challenger, and a namespace
of its own built from the same kustomize base. The L1, the superchain contracts and the
observability stack are shared. None of that second chain exists here.

## A faster end-to-end run

CI runs the end-to-end path in two parallel jobs, the chain and the fault proofs, about
an hour each on a GitHub runner. Much of it is waiting on the L1: its slots are 3 s
([values.env](../../infra/devnet/l1/values.env)) on the mainnet preset of 32 slots an
epoch, so a block is final after some three minutes, and the drills wait for finality
and the dispute's clocks. The minimal preset, 8 slots an epoch, would bring finality
under a minute; it is not used, because every delay the drills and checks wait for
would have to be measured again on it.
