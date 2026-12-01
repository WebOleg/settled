# Roadmap

The only file in the repository that describes work not done yet. Each stage ends
when its "done when" line is true and is shown by something in the repository.

| Stage | Goal | Done when | Status |
|---|---|---|---|
| 0. Foundation | Repository, rules, tooling | Rules are written and the local checks run with one command | Done |
| 1. Devnet | A local L1 and an OP Stack L2 with a verifier node | `make up` starts the chain and the verifier derives the same state from L1 alone | Done |
| 2. Output proposals | op-proposer posts the L2 state to the L1, and every proposal is recomputed independently | A withdrawal started on the L2 is proven and finalized on the L1 against a game the proposer created | Done |
| 3. Observability | Metrics, dashboards and alerts for the chain | Every alert has a documented meaning, a threshold and a runbook | Done |
| 4. Contracts | A small set of audited-style Solidity contracts | Unit, fuzz and invariant tests pass; a written review lists every finding | Done |
| 5. Bridge and ledger | A Go service that moves funds between L1 and L2 | Deposits credit only at finality, reorgs reverse in the ledger, a withdrawal is paid once under retries and races | Done |
| 6. Kubernetes and end-to-end CI | The same system on local Kubernetes, tested end to end in CI | CI starts the devnet and runs the end-to-end tests on every push | Done |
| 7. Incident drills | Planned failures with runbooks and post-mortems | Each drill has a runbook and a post-mortem, including a verifier rebuilt from the L1 with peer-to-peer off, a wrong proposal blacklisted by the guardian, and a transaction forced in through the L1 | Done |
| 8. Upgrades | Node and contract upgrades, a scheduled hard fork | An upgrade and a hard fork activation are done on the devnet with a written checklist | Done: the running L2 moved from op-node v1.20.2 and op-reth v2.9.0 to v1.21.0 and v2.10.0 one node at a time, and Karst scheduled after genesis and activated, its system contracts upgraded, both in CI with their checklists ([docs/upgrades](docs/upgrades/README.md)) |
| 9. Fault proofs | A dispute game on the devnet under attack | An invalid output is challenged and loses | Done: kona-client patched to take the devnet's L1 and built for its L2 with its absolute prestate; the permissionless super-root game on it (type 9) registered and played by op-challenger; a wrong root posted by an account with no role is countered and loses, and a true root disputed down to the last level is defended by step(), the MIPS VM on the L1 running kona-client's instruction, in CI ([docs/faultproofs](docs/faultproofs/README.md)) |
| 10. Notes | Rust clients and ZK proving, read and explained | Written notes link to the upstream code they describe | Done: op-reth's block building, L1 info, header rules and node; kona's client and host, preimage keys, boot inputs, derivation and super-root transitions; the ZK dispute game and its verifier, each linked to the upstream file at the commit the devnet runs or builds ([docs/notes](docs/notes/README.md)) |

Output proposals come before the bridge: a withdrawal can only be paid on the L1 against
an output root that a dispute game has settled, so the bridge has nothing to finalize
without them. The static checks run in CI from stage 1 on; stage 6 adds the devnet to
CI.
