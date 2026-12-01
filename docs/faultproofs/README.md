# Fault proofs

Stage 9 shows a dispute game on the devnet under attack: an invalid output root is
challenged and loses, down to the step the fault-proof VM executes on the L1.

The devnet's L2 has Karst, and since Karst the respected permissionless game type is
CANNON_KONA (8), and on super roots, as this deployment proposes, SUPER_CANNON_KONA (9): the MIPS VM, cannon, runs kona-client, the Rust fault-proof program.
The program is built for the chains it can prove, and a game of that type commits to
the hash of its starting state, the absolute prestate.

| Part | Where | State |
|---|---|---|
| [kona-client for the devnet's L1 and L2](kona.md) | `make kona-check`, `make kona-prestate` | Built in CI, in `make e2e`, with its prestate |
| [The permissionless kona game](game.md) | `make drill-kona-game`, `make drill-kona-step` | Type 9 registered with that prestate; op-challenger defeats a wrong root, and defends a true one down to the VM's step on the L1, in `make e2e` |
