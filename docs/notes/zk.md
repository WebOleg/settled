# Proving with a zkVM instead of bisecting

The dispute game played on this devnet ([game.md](../faultproofs/game.md)) is interactive:
two players bisect a disagreement down to one VM instruction, which the L1 executes. A
zero-knowledge game replaces the bisection with one proof that the whole transition is
right. The contracts below are in the optimism monorepo at `a4f6341`, the commit kona is
built from here, and derive from Succinct's OP Succinct. The deployment knows the type
but does not use it: its `l1-addresses.json` lists `ZkDisputeGameImpl` at the zero address.

## The game

[`ZKDisputeGame.sol`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/packages/contracts-bedrock/src/dispute/zk/ZKDisputeGame.sol),
type 10, on super roots like the deployment's other games:

| Step | What happens |
|---|---|
| `initialize` | A proposer posts a root with a bond, on a parent game or on the anchor |
| `challenge` | Anyone may challenge it once, with the challenger bond; the prove deadline starts |
| `prove` | Anyone may prove the root: `verifier().verify(absolutePrestate(), publicValues, proof)`, where the public values are the L1 head, the starting root, the claimed root, its timestamp and the prover |
| `resolve` | Unchallenged after the challenge window, or proved: DEFENDER_WINS. Challenged and not proved in time: CHALLENGER_WINS. A parent that lost makes its children lose |

There is no bisection, no clock per move and no step: the cost moves off chain, to
whoever makes the proof, and the dispute takes one transaction to settle.

## The verifier

[`SP1PlonkAdapter.sol`](https://github.com/ethereum-optimism/optimism/blob/a4f634178bbf219a3d455e1ac3d1182a266786ad/packages/contracts-bedrock/src/dispute/zk/SP1PlonkAdapter.sol)
puts SP1's PLONK verifier behind `IZKVerifier.verify(programId, publicValues, proof)`.
`programId` is the game's absolute prestate: here not a cannon state hash but the
verification key of the program the zkVM ran. The program is the same kind of program as
kona's client: derivation and execution over data addressed by hash, compiled for SP1's
RISC-V zkVM instead of cannon's MIPS. What makes a cannon game safe makes this one safe:
the prestate fixes the program, and the program fixes the rules, here the configs of the
L2 and the L1 compiled into it.

## What it would take here

The same preparation this devnet made for cannon: a program built for its L2 and L1
(kona's registry patched for the L1, as for cannon), its verification key as type 10's
prestate, a proof system's verifier on the L1, and a prover with the hardware to prove a
range of blocks within the prove deadline.
