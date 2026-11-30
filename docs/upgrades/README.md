# Upgrades

Each upgrade of the devnet is done the way it is on a production network: scheduled,
checked before, watched at activation and checked after, by a written checklist, and
shown by a `make` target that runs in CI as part of `make e2e`.

| Upgrade | Target | What changes |
|---|---|---|
| [Karst, a scheduled hard fork](karst.md) | `make l2-fork-check` | The L2's consensus and execution rules, and its system contracts, at a block set in advance |
