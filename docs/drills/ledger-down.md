# Drill: a stopped ledger

`make bridge-drill` ([scripts/bridge/bridge-drill.sh](../../scripts/bridge/bridge-drill.sh)).

## The incident

The ledger's PostgreSQL holds the exchange's books. Down, the deposit indexer cannot
step: no deposit is credited and no withdrawal settled until it is back.

## Runbook

[DepositIndexerStale](../runbooks.md#depositindexerstale).

## Post-mortem

From the drill's run in CI, [e2e run 46488628656](https://github.com/WebOleg/settled/actions/runs/46488628656) on 2026-11-30 (times on the runner's clock, UTC).

| Time | What happened |
|---|---|
| 19:34:18 | postgres stopped; the indexer's last step was 2 s before |
| 19:36:29 | DepositIndexerStale fires, 131 s after the stop, and reaches Alertmanager at once |
| 19:36:29 | postgres started again |
| 19:36:44 | The alert clears, 15 s later; the indexer stepped 4 s before |

- Impact: for two minutes nothing was credited or settled; nothing was lost or posted
  twice, and the bridge's checks that ran after it reconciled the ledger to the wei.
- Follow-up: none open.
