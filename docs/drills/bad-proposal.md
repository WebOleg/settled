# Drill: a wrong proposal, blacklisted by the guardian

`make drill-bad-proposal` ([scripts/drills/bad-proposal.sh](../../scripts/drills/bad-proposal.sh),
[cmd/l2-bad-game](../../cmd/l2-bad-game/main.go), [cmd/l2-games](../../cmd/l2-games/main.go)).

## The incident

The deployment respects dispute games of type 5, `SUPER_PERMISSIONED_CANNON`
([devnet.md](../design/devnet.md)): only the proposer can create one, and it resolves for
the proposer the moment it is created, with no challenge step. A withdrawal can be
finalized against a game once the AnchorStateRegistry counts it as final, 30 s after it
resolved on the devnet (3.5 days in production). A wrong root, from a stolen proposer
key or a broken proposer, would let a withdrawal be proven against a state the L2 never
had. The only defence is someone recomputing every game, and the guardian blacklisting a
wrong one in the registry before that delay ends.

## What the drill shows

| Step | Shown by |
|---|---|
| Before | The last three games check out; op-proposer is stopped, since its key is used by hand |
| The wrong game | With the proposer's key, a game claims the verifier's safe block with its output root changed in one byte; the factory accepts it, it resolves `DEFENDER_WINS` |
| Detected | `l2-games` recomputes the claim from the verifier's op-reth and op-node, finds the root wrong and not blacklisted, and fails, saying when it would count as final |
| Blacklisted in time | `l2-games -blacklist`, as the guardian, sends `blacklistDisputeGame` to the registry; the L1 block that holds it is before the game would have counted as final, and the registry holds the game blacklisted |
| After the delay | The registry holds the game's claim invalid; `l2-games` passes, showing the game blacklisted; op-proposer is started again |

## Runbook

`make l2-games` fails on a game whose root claim differs from the one recomputed from
the verifier.

Look at:
- Its output: the game, the L2 block it claims, the claimed and the recomputed root, and
  when it counts as final.
- Whether op-node and op-reth on the verifier agree with each other (the check compares
  both): if they do not, the verifier is the problem, not the game.

Do, before the game counts as final:
- Blacklist it as the guardian: `go run ./cmd/l2-games -last <n> -blacklist`. Every
  wrong game among the last `<n>` is blacklisted, and the command fails if that landed
  too late.
- Stop the proposer (`kubectl --context kind-settled -n settled-l2 scale
  statefulset/op-proposer --replicas=0`) and treat its key as stolen until shown
  otherwise.
- A game that counted as final before it was blacklisted can still have been used: the
  guardian can then retire every game created so far with
  `AnchorStateRegistry.updateRetirementTimestamp`, and pause the portal.
