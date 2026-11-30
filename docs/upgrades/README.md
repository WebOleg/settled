# Upgrades

Each upgrade of the devnet is done the way it is on a production network: scheduled,
checked before, watched at activation and checked after, by a written checklist, and
shown by a `make` target that runs in CI as part of `make e2e`.

| Upgrade | Target | What changes |
|---|---|---|
| [A node release](node-release.md) | `make l2-upgrade` | op-node v1.20.2 and op-reth v2.9.0 to v1.21.0 and v2.10.0, on the running chain, one node at a time |
| [Karst, a scheduled hard fork](karst.md) | `make l2-fork-check` | The L2's consensus and execution rules, and its system contracts, at a block set in advance |
