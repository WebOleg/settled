# Drill: a stopped batcher

`make alert-drill` ([scripts/observability/alert-drill.sh](../../scripts/observability/alert-drill.sh)).

## The incident

The batcher posts the L2's blocks to the L1. Stopped, the L2 goes on making blocks but
none becomes safe: nothing that waits for safety moves, and every block not yet posted
exists only on the sequencer.

## Runbook

[BatchesNotReachingL1](../runbooks.md#batchesnotreachingl1) and
[TargetDown](../runbooks.md#targetdown).

## Post-mortem

From the drill's run in CI, [e2e run 46488628656](https://github.com/WebOleg/settled/actions/runs/46488628656) on 2026-11-30 (times on the runner's clock, UTC).

| Time | What happened |
|---|---|
| 19:29:36 | op-batcher stopped; the L2 was 20 s ahead of the L1 |
| 19:32:36 | 180 s of L2 not on the L1: BatchesNotReachingL1 pending |
| 19:33:37 | It fires, 241 s after the stop, and reaches Alertmanager at once; TargetDown fires for the batcher |
| 19:33:37 | op-batcher started again; it posts every block since the safe head |
| 19:34:18 | Both alerts clear, 41 s later; the L2 is 12 s ahead of the L1 |

- Impact: for four minutes no L2 block became safe; none was lost.
- Detection took 3 minutes of lag plus 1 minute held, as the rule says; the minute held
  keeps a slow L1 block from paging anyone.
- Follow-up: none open.
