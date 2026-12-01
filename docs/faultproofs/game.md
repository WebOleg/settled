# The permissionless kona game

The deployment proposes super roots: its games are of type 5, SUPER_PERMISSIONED, which
only the proposer may create and which resolve at once; a wrong one is caught by
recomputing it and blacklisted by the guardian ([the drill](../drills/bad-proposal.md)).
The permissionless game on super roots whose program is kona is type 9,
SUPER_CANNON_KONA: anyone may create one with a bond, anyone may counter its claims, and
a dispute that reaches a single instruction is settled by the MIPS VM on the L1 running
kona-client's interop variant.

## Type 9 on the devnet

| Part | What | Where |
|---|---|---|
| The game | The deployment's SuperFaultDisputeGame, with the arguments the factory keeps for type 9: kona's interop prestate for this L2, the MIPS VM, the AnchorStateRegistry, the permissionless DelayedWETH, a zero chain id; a bond of 0.1 ETH | `cmd/l2-kona-game -register`, sent by the chain admin, which owns the factory, funded by `make l2-fund` |
| The program | kona-client's interop variant, built for this L2 and its L1 | `make kona-prestate` ([kona.md](kona.md)) |
| The honest player | op-challenger v1.12.0, with cannon and kona-host from its image, on that prestate | [infra/k8s/challenger](../../infra/k8s/challenger/challenger.yaml), `scripts/faultproofs/challenger-up.sh` |
| Withdrawals | Unchanged: they are proven against the respected type, still 5 | `l2-kona-game -register` checks it |
| The tools of type 5 | `make l2-games` lists a game of type 9 as not a proposal; `l2-withdraw` proves against the newest game of type 5, past any of type 9 | `cmd/l2-games`, `cmd/l2-withdraw` |

## The drill

`make drill-kona-game` ([scripts/drills/kona-game.sh](../../scripts/drills/kona-game.sh)):

| Step | Shown by |
|---|---|
| Type 9 registered | The factory's implementation, arguments and bond for type 9 read back; the respected type still 5 |
| op-challenger up | Its prestate copied into its volume and checked by size; running 20 s after the start without a restart |
| The attack | An account that holds no role creates a type 9 game whose super root claims the verifier's safe L2 block with a wrong output root, with the bond |
| The defence | The challenger counters the root; the attacker does not answer; when the attacker's clock runs out the root counts as countered; the game resolves CHALLENGER_WINS |

## The first run

On the devnet on this machine, 2026-12-01 (game 157, L1 block 11602):

| Step | Result |
|---|---|
| Type 9 | `SuperFaultDisputeGameImpl` with the interop prestate `0x03d3faf3...2a3c`, MIPS, the AnchorStateRegistry and the permissionless DelayedWETH; bond 0.1 ETH; the respected type still 5 |
| The attack | Account `0x40C9...a01b`, no role, claims L2 block 80986 with root `0x5fc2...6397`; the chain's is `0x93e4...9eba` |
| The counter | By the challenger, 12 s after the game appeared |
| The end | CHALLENGER_WINS, 168 s after it appeared: the attacker's clock ran out |
| The proposer's games | `make l2-games` after it: games 154, 155 and 158 checked ok; 156 and 157, of type 9, listed as not proposals |

The attacker in this drill stops at the first counter, so the game ends on the clock:
what it shows is that a wrong root posted by anyone is countered and loses without the
guardian. The next drill plays a game to the end.

## Down to the VM's step

`make drill-kona-step` ([scripts/drills/kona-step.sh](../../scripts/drills/kona-step.sh),
`l2-kona-game -dispute`). A claim at the last level of the game can only be countered by
`step()`, which runs one instruction of the program in the MIPS VM on the L1. The depth
of a claim says who posted it, so for that claim to be the dishonest player's, the
honest one must hold the root: an account with no role posts the chain's true super
root, and the attacker disputes it.

| Step | Shown by |
|---|---|
| The true root | Created by an account with no role, with the bond; op-challenger agrees with it and defends it |
| The super-root levels, 1 to 30 | The attacker answers each of op-challenger's claims with a wrong one, one level down |
| The split, depth 31 | The attacker's first claim on the execution trace says the VM found the transition invalid, as the contract requires of an attack; op-challenger runs cannon on kona-client to answer it |
| The execution trace, 32 to 73 | The bisection goes on over instructions; the attacker's bond reaches 60 ETH at the last level |
| The step | op-challenger counters the attacker's last claim by `step()`: the MIPS VM on the L1 executes kona-client's instruction from the absolute prestate; no claim is posted under it |
| The end | DEFENDER_WINS: the true root stands |

kona-host replays the block from raw headers, receipts and execution witnesses, which
it reads with `debug_getRawHeader`, `debug_getRawReceipts` and `debug_executePayload`:
the verifier's op-reth serves the `debug` namespace for it, to the pods its network
policies name ([infra/k8s/l2/verifier.yaml](../../infra/k8s/l2/verifier.yaml)). Without it
the first run stopped at the split, kona-host asking 380 times and op-challenger unable
to answer.

The run on this machine, 2026-12-01 (game 189):

| Moment | After |
|---|---|
| Depth 1, the attacker against the true root | 6 s |
| Depth 31, the attacker's claim on the execution trace | 347 s |
| Depth 73, the attacker's last claim, bond 60 ETH | 852 s |
| `step()` by op-challenger | 875 s |
| DEFENDER_WINS | 1,824 s, once every claim's clock had run out |
