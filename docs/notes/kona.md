# kona, the fault-proof program

kona is the OP Stack's derivation and execution in Rust, written to run inside a
fault-proof VM. This devnet builds its client for its own L2 and L1
([docs/faultproofs/kona.md](../faultproofs/kona.md)) at kona-node v1.12.0, commit `a4f6341`,
and its dispute game of type 9 runs it under cannon ([game.md](../faultproofs/game.md)).

## One program, two halves

The client, [`bin/client`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/bin/client), runs inside the VM: a MIPS64 program
with no network and no files. Every byte it reads comes from the preimage oracle, by key.
The host, [`bin/host`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/bin/host), runs outside: it answers the client's
requests, fetching what they name from the L1 and L2 nodes and keeping it. On chain there
is no host: the PreimageOracle contract holds the preimages that a step needs, and anyone
may add one whose key it can check.

The keys are typed, [`crates/proof/preimage/src/key.rs`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/crates/proof/preimage/src/key.rs):
`Local` (1) for the game's own inputs, `Keccak256` (2) and `Sha256` (4) for data
addressed by its hash, `Blob` (5) for a field element of a blob under its KZG commitment,
`Precompile` (6) for the result of an accelerated precompile. Only the local keys are not
addressed by content: the game itself provides them.

## What the client is told, and what it may assume

[`crates/proof/proof/src/boot.rs`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/crates/proof/proof/src/boot.rs)
(`BootInfo::load`) reads the local keys: the L1 head the game was created at, the agreed
output root, the claimed one and its block, the chain id. The rollup config is looked up
by chain id in `ROLLUP_CONFIGS`, compiled in; the L1's config in `L1_CONFIGS`. Either can
fall back to a local key, which only an off-chain host can serve: a step on the L1 has
no such host. That is why a custom chain on a custom L1 needs both in the program, and
the patch this repository carries ([infra/kona](../../infra/kona/registry-custom-l1s.patch))
adds L1 configs to what a build may embed.

## Deriving and executing

[`bin/client/src/single.rs`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/bin/client/src/single.rs) (`run`) is the
single-chain program: from the agreed output root it finds the safe head, builds the
derivation pipeline over the oracle (`OraclePipeline`), and drives it to the claimed block
with [`crates/proof/driver`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/crates/proof/driver/src/core.rs): the pipeline
turns L1 data (batches, deposits, system config changes) into payload attributes, the
executor of [`crates/proof/executor`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/crates/proof/executor/src/builder/core.rs)
executes them statelessly, reading state through the oracle by trie node hash. The output
root it reaches is compared with the claim: equal, the program exits 0; different, it fails,
and that exit code is what the VM's last step proves.

## Super roots

The interop variant, [`bin/client/src/kona_interop.rs`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/bin/client/src/kona_interop.rs)
and [`bin/client/src/interop`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/bin/client/src/interop/mod.rs), proves a
transition between super roots: the output roots of every chain of a dependency set at one
timestamp. The claim is split into steps: one per chain, each deriving that chain's next
block ([`transition.rs`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/bin/client/src/interop/transition.rs)), then a last
step that checks the messages between chains and replaces any block that used an invalid
one ([`consolidate.rs`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/rust/kona/bin/client/src/interop/consolidate.rs)). This devnet's
games are on super roots of its one chain, so its type 9 game runs this variant; with one
chain the consolidation has no messages to check.
