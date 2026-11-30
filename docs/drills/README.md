# Incident drills

Each drill breaks the devnet on purpose, the way a real incident would, and shows it
detected and repaired by the steps of its runbook. Every drill is a `make` target, runs
in CI as part of `make e2e` on every push to `main`, and has a page here with its
runbook: what the incident is, how it shows, what to look at and what to do.

| Drill | Target | The incident |
|---|---|---|
| [A transaction forced in through the L1](forced-tx.md) | `make drill-forced-tx` | The sequencer does not take a user's transactions |
| [A wrong proposal, blacklisted](bad-proposal.md) | `make drill-bad-proposal` | The proposer's key posts a wrong state root to the L1 |
| [The verifier rebuilt from the L1](verifier-rebuild.md) | `make drill-verifier-rebuild` | The verifier's data is lost, and peer-to-peer cannot be trusted |
| A stopped batcher | `make alert-drill` | No batch reaches the L1 ([runbook](../runbooks.md#batchesnotreachingl1)) |
| A stopped ledger | `make bridge-drill` | The ledger's PostgreSQL is down ([runbook](../runbooks.md#depositindexerstale)) |
