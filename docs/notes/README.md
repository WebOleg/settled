# Notes

What the Rust clients this devnet runs do, and how a zero-knowledge proof can replace the
interactive dispute game, read from their code. Each note links to the upstream file it
describes, at the commit the devnet runs or builds, and to the place in this repository
that depends on it.

| Note | Code | Commit |
|---|---|---|
| [op-reth, the L2's execution client](op-reth.md) | `rust/op-reth` | op-reth v2.10.0, `65e8033`, as both nodes run it |
| [kona, the fault-proof program](kona.md) | `rust/kona` | kona-node v1.12.0, `a4f6341`, as `make kona-prestate` builds it |
| [Proving with a zkVM instead of bisecting](zk.md) | `packages/contracts-bedrock/src/dispute/zk` | `a4f6341` |

[What this devnet does not run](production.md): a cloud built from code, more than one
chain, and a faster end-to-end run, with what in this repository each would build on.
