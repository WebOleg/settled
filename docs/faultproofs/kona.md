# kona-client for the devnet

kona-client embeds the configs of every chain it can prove and of their L1s: the
Superchain Registry's chains, a build's custom chains (`KONA_CUSTOM_CONFIGS_DIR`), and
the L1s mainnet, Sepolia and Holesky. A custom chain on any other L1 fails the build in
kona-registry's build script, and the program could not load that L1's config on chain:
it comes from the registry or from a local preimage only an off-chain host serves. The
devnet's L1 (chain 3151908) is such an L1.

## The patch

[infra/kona/registry-custom-l1s.patch](../../infra/kona/registry-custom-l1s.patch), on
the optimism monorepo at kona-node v1.12.0 ([infra/kona/source.env](../../infra/kona/source.env),
pinned by commit), lets a build's custom configs hold the L1's config too. Nothing in it
is tied to this devnet:

| File | Change |
|---|---|
| `build.rs` | `l1Configs.json` in the custom configs: L1 chain configs in the form of a genesis file's `"config"`, copied beside the registry's configs; one may not replace mainnet, Sepolia or Holesky |
| `build_checks.rs` | A custom chain may be on one of those L1s too |
| `src/superchain.rs` | Those L1 configs are added to `L1_CONFIGS`, where the program looks its L1 up |
| `etc/l1Configs.json` | Empty: a build without custom L1s is unchanged |
| `tests/build_checks.rs` | The check with and without a custom L1 |
| `tests/custom_l1.rs` | With custom configs: each L1 embedded, and the rollup config the registry derives for a chain written out |
| `rust/justfile`, `cannon-repro.dockerfile` | The build's `mise install` asks GitHub's API for its tools' releases; given `GITHUB_TOKEN`, it does so signed in, the token passed as a BuildKit secret to that step alone. Unsigned, a shared CI runner hits the rate limit. The prestate does not depend on it |

## The build

[scripts/faultproofs/kona-prestate.sh](../../scripts/faultproofs/kona-prestate.sh):

| Step | Shown by |
|---|---|
| The source | Fetched at the pinned commit and checked; the patch applied |
| The L2's configs | [scripts/faultproofs/kona-configs.sh](../../scripts/faultproofs/kona-configs.sh), from the rollup config op-node runs, the L1 contracts' addresses and the L1's chain config |
| kona-registry with them | Its tests pass natively; the L1 embedded; the rollup config it derives for the L2 equal to op-node's in every consensus field compared (`make kona-check` stops here, in minutes) |
| The program and its prestate | The upstream reproducible build in Docker (linux/amd64), as release prestates are built; the absolute prestate's hash; the chain's name and its L1's id found in the program |

Two builds of kona-client for the same devnet on an arm64 Mac, one from nothing (19 min
under emulation) and one on Docker's cache (5 min), gave the same absolute prestate,
`0x03a2036b...84c0`.

The prestate holds the L2's genesis, so each new devnet has its own: `make e2e` builds it
after the checks. In the one run that built it beside them, from `make up` on (e2e run
46607589329), the sequencer's op-node pod was gone in the middle of its upgrade and the
upgrade failed; it had not before. Nothing proves the build caused it, and nothing the
checks show is worth the doubt: the build runs alone.
Results are in `.devnet/kona`. On an arm64 Mac the build runs under emulation and takes
hours; `make kona-check` is the quick check there.
