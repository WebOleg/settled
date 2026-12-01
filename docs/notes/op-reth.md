# op-reth, the L2's execution client

op-reth is reth with the OP Stack's rules: it runs both the sequencer's and the
verifier's chain here (v2.10.0, commit `65e8033`, which `web3_clientVersion` reports as
`op-reth/v2.10.0-65e80332`). op-node drives it over the Engine API: it hands op-reth the
attributes of the next block, op-reth builds or checks the block, and op-node decides
what is safe and final.

## A block is built in a fixed order

[`payload/src/builder.rs`](https://github.com/ethereum-optimism/optimism/blob/65e803329acd2bfd6fca0b3ff2012f7c55aa1bdf/rust/op-reth/crates/payload/src/builder.rs) (`OpBuilder::build`):

1. The pre-execution changes: system calls, such as the beacon root contract's.
2. The sequencer's transactions from the payload attributes, which op-node made: the
   L1-attributes deposit first, then the user deposits read from the L1, then, at a fork's
   block, its upgrade transactions.
3. Only if the attributes allow it (`no_tx_pool` false), transactions from the mempool.
4. The roots: transactions, receipts, state.

A verifier derives the same attributes from the L1 with `no_tx_pool` set, so it can only
reproduce the block, never add to it. Karst's block on this devnet is the attributes'
case at its largest: 31 upgrade deposits after the L1-attributes one, its gas limit raised
for them ([docs/upgrades/karst.md](../upgrades/karst.md)).

`is_tx_over_limits` in the same file stops a transaction from entering a block on gas,
on the batcher's data-availability limits (`miner_setMaxDASize`), and since Jovian on the
block's DA footprint: the DA bytes so far times the footprint scalar must stay below the
gas limit. The deployment sets that scalar to 400 (`daFootprintGasScalar` in
[internal/l2intent](../../internal/l2intent/l2intent.go)).

## The first transaction says what the L1 is

[`evm/src/l1.rs`](https://github.com/ethereum-optimism/optimism/blob/65e803329acd2bfd6fca0b3ff2012f7c55aa1bdf/rust/op-reth/crates/evm/src/l1.rs) reads `L1BlockInfo` from the block's first
transaction, the L1-attributes deposit, by its selector (`setL1BlockValuesEcotone`,
`...Isthmus`, `...Jovian`): the L1 base fee and blob base fee and the scalars that price an
L2 transaction's L1 data. Every block has it; a block without it is invalid.

## What the header must hold

[`consensus/src/lib.rs`](https://github.com/ethereum-optimism/optimism/blob/65e803329acd2bfd6fca0b3ff2012f7c55aa1bdf/rust/op-reth/crates/consensus/src/lib.rs) checks `extraData` against the fork
active at the block's time: empty before Holocene, the EIP-1559 parameters since, with
the minimum base fee since Jovian. The devnet's blocks carry 17 bytes,
`0x01 000000fa 00000006 0000000000000000`: version 1, denominator 250, elasticity 6,
minimum base fee 0.

[`consensus/src/validation/isthmus.rs`](https://github.com/ethereum-optimism/optimism/blob/65e803329acd2bfd6fca0b3ff2012f7c55aa1bdf/rust/op-reth/crates/consensus/src/validation/isthmus.rs): since
Isthmus the header's `withdrawalsRoot` is the storage root of the L2ToL1MessagePasser
predeploy after the block. An output root commits to that same root, which is why
[internal/disputegame](../../internal/disputegame/disputegame.go) takes it from
`eth_getProof` of the passer (`OutputAt`) when it recomputes a proposal, and why a
withdrawal's proof against a game is a proof into that storage.

## How the node is put together

[`node/src/node.rs`](https://github.com/ethereum-optimism/optimism/blob/65e803329acd2bfd6fca0b3ff2012f7c55aa1bdf/rust/op-reth/crates/node/src/node.rs) assembles reth's node from OP parts: the
chain spec, the transaction pool, the payload builder above, the EVM configuration of
[`evm/src/lib.rs`](https://github.com/ethereum-optimism/optimism/blob/65e803329acd2bfd6fca0b3ff2012f7c55aa1bdf/rust/op-reth/crates/evm/src/lib.rs) (`OpEvmConfig`), the consensus checks and the
Engine API types. The chain spec comes from the deployment's `genesis.json` here
(`--chain`), with the fork times op-deployer wrote; op-node's `rollup.json` holds the same
times, which [cmd/l2-fork-check](../../cmd/l2-fork-check/main.go) checks agree.
