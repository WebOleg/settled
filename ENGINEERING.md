# Engineering rules

These rules apply to everything in this repository. A section is added in the same
commit as the first code it governs, so this file never describes code that does not
exist.

## Principles

1. Facts first. A version, a number, a command or a claim about how something works is
   checked in the code, the upstream docs or a real run before it is written down.
   Anything not checked is marked `not verified`.
2. Built as for production. A shortcut is either fixed before the commit or written
   down as a known limit with its reason.
3. Local first. Everything runs on one machine and needs no cloud account.
4. Proof over promise. Every claim in the README links to the test, output, dashboard
   or post-mortem that shows it.
5. One standard way per kind of thing. When a way to do something exists, it is used.
   A second way is not added next to it.
6. A change leaves the next change easier. A fix that only works for the case in
   front of it is not finished.
7. Scope is explicit. What the project deliberately does not do is listed in the
   README, so a missing feature reads as a decision.

## Documentation

- A document describes only what exists in the repository now. Plans live only in
  [ROADMAP.md](ROADMAP.md).
- Plain English: short sentences, concrete words, no marketing.
- A document is added in the same commit as the thing it describes, and changed in
  the same commit as the behaviour it describes.
- One fact lives in one place. Other documents link to it instead of copying it.
- Every number, command or behaviour can be checked against code, a test or output.
- No secrets, no addresses that hold real funds, no paths from a personal machine.

## Commits and history

- One commit is one change. The history of `main` reads as a log of the project.
- The subject line is `type: summary`, at most 72 characters. Types: `feat`, `fix`,
  `docs`, `test`, `refactor`, `chore`.
- The body has three parts: why the change was made, what changed by behaviour, and
  how it was tested.
- Pushed history on `main` is never rewritten.
- Commits are authored with the GitHub noreply address.

## Security baseline

- Secrets never enter git, logs, command output or documents. They are read from the
  OS keychain at run time.
- `.gitignore` keeps env files, key files and local runtime data out of git.
- A secret that reaches a commit is treated as leaked: it is rotated, not only removed
  from history.
- Every container image is pinned by digest; the tag is kept for the reader. A tag
  can be moved to other content, a digest cannot. A digest is added only after it was
  compared with the one the registry serves for the tag.
- Key files are created readable by their owner only (mode 600, in a directory with
  mode 700) and are never overwritten. A key file that others can read is refused, not
  fixed silently.
- A known vulnerability that has a fix does not stay. `make check-vuln` fails on one in
  the Go module or in the tools it builds, on a CRITICAL or HIGH in an image built
  here, and on a CRITICAL in any image pinned by digest. One that no image fixes yet is
  accepted only in [security/vuln-exceptions.json](security/vuln-exceptions.json), for
  that image and tag, with the reason and a date at most 180 days ahead; an exception
  that has expired or that no finding needs fails too. CI runs it again every day
  ([.github/workflows/vuln.yml](.github/workflows/vuln.yml)).
- An image whose maker signs it is checked against that maker's identity in the
  Sigstore transparency log: Trivy's, Foundry's and policy-controller's release
  workflows on the image's tag, and distroless' Google account; an OP Stack image
  against its SLSA provenance from its release tag. Trivy runs only after its own
  signature is checked.
- The cluster runs only images signed by the devnet's key, from its internal registry:
  the images built here with their SBOM and build provenance, every other image
  promoted there after its maker's check, with an attestation of where it came from.
  Its admission webhook refuses anything else and fails closed
  ([docs/design/kubernetes.md](docs/design/kubernetes.md)).
- A container that must reach the internet (Trivy, the cluster's registry cache, the
  builder of every image built here) sits on a Docker network with no way out and goes
  through the egress proxy, which knows it by its role, lets the role through only to
  the hosts [infra/egress/acl.yaml](infra/egress/acl.yaml) lists for it, refuses a
  client with no role and logs every connection
  ([docs/design/egress.md](docs/design/egress.md)). A host is added to a list in a
  commit, with its reason.

## Local checks

`make check` runs every check. A commit is pushed only after it passes, and CI runs the
same `make check` again on every push to `main` and every pull request
([.github/workflows/check.yml](.github/workflows/check.yml)). On every push to `main`, CI
also runs the devnet end to end on a new kind cluster, `make e2e`
([.github/workflows/e2e.yml](.github/workflows/e2e.yml)): `make up` from nothing, the
cluster's isolation and its admission of signed images only, the ledger reconciled with the chain, a deposit, a withdrawal
through the payer, the signer and kms-dev, and the drills. A branch under `e2e/` runs it
before a change reaches `main`. `make help` lists the targets.

| Target | Tool | Fails on |
|---|---|---|
| `check-docs` | [scripts/check-docs.sh](scripts/check-docs.sh) | CRLF line endings, a missing final newline, trailing spaces outside Markdown, an em dash in Markdown, a relative link to a file that does not exist |
| `check-images` | [scripts/check-images.sh](scripts/check-images.sh) | a container image in a manifest, a script, the Makefile or a Dockerfile `FROM` that is not pinned by digest; an image built from the repository whose Dockerfile or `.dockerignore` leaves out a package its command is built from; an image built off the builder behind the egress proxy |
| `check-k8s` | [scripts/check-k8s.sh](scripts/check-k8s.sh): kustomize, kubeconform, [cmd/k8s-lint](cmd/k8s-lint/main.go) | a kustomization under `infra/k8s` that does not build, an object not valid for the cluster's Kubernetes version (strict, schemas pinned to a commit), a namespace without restricted Pod Security or a default-deny network policy, a workload with an image not pinned by digest, root, privilege escalation, a capability kept, a writable root or a service account token without a stated reason, variables for the namespace's services, an image from a registry no cache of the cluster fronts, or no CPU and memory request and memory limit |
| `check-shell` | shellcheck | any finding in a tracked shell script |
| `check-secrets` | gitleaks | a secret anywhere in the git history; findings are printed redacted |
| `check-go` | [scripts/check-go.sh](scripts/check-go.sh): one Go release, gofmt, go vet, go test | a Go release that is not the one go.mod names, in the go running the check, in CI or in the build stage of an image built here; an unformatted file, a vet finding or a failing test; the ledger's tests run against a throwaway PostgreSQL in the pinned image ([scripts/lib/postgres.sh](scripts/lib/postgres.sh)) |
| `check-contracts` | [scripts/contracts/check.sh](scripts/contracts/check.sh), forge in the pinned Foundry image | an unformatted contract, a compiler warning, a source file that built no artifact, a failing test, unit test gas that differs from `contracts/.gas-snapshot`, a symbolic test Halmos does not prove, a forge lint finding, or a Slither finding not reviewed in `contracts/slither.db.json` |
| `check-bridge` | [scripts/check-bridge.sh](scripts/check-bridge.sh): [cmd/bridge-e2e](cmd/bridge-e2e/main.go), [cmd/suspense](cmd/suspense/main.go) and [cmd/payer-e2e](cmd/payer-e2e/main.go) against anvil from the Foundry image and a throwaway PostgreSQL | a deposit credited before its block is final, a deposit a reorganisation removed still held or credited, a transaction that came back in another block credited twice, a payment without the ledger not in suspense or resolved without a second operator, a withdrawal paid twice or not at all after a failed send, a reorganisation, two payers at once or a fee rise, a nonce used twice or skipped, a transaction left open, a transaction signed that the ledger does not hold or that passes the signer's velocity limit, a transaction of the payer's without the signer's record, a rotated key the payer does not follow or that leaves the old one its role, books that disagree with the journal or with the vault on chain |
| `check-vuln` | [scripts/check-vuln.sh](scripts/check-vuln.sh): govulncheck, cosign, Trivy | a known vulnerability with a fix in the Go module or in the tools of `tools/go.mod`; an image whose maker signs it without that maker's signature; a CRITICAL or HIGH with a fix in an image built here; a CRITICAL with a fix in a pinned image that [security/vuln-exceptions.json](security/vuln-exceptions.json) does not accept; an exception that has expired, runs more than 180 days or is no longer needed |

The checks run with gitleaks 8.30.1, shellcheck 0.11.0, Go 1.26.11, PostgreSQL 18.7, Foundry v1.10.1, Halmos 0.3.3 and Slither 0.11.6,
kustomize v5.8.2, kubeconform v0.8.0, govulncheck v1.9.0 and cosign v3.1.3 (pinned in [tools/go.mod](tools/go.mod)), and Trivy 0.76.2 (its image pinned by digest), locally and in CI. CI installs shellcheck and gitleaks with
[scripts/ci/install-tools.sh](scripts/ci/install-tools.sh), which checks each release
archive against its sha256 first, and pins every GitHub action by commit SHA. A tool is
upgraded in both places in one commit. kona's prestate build (`make kona-prestate`) runs
with just 1.59.0, which CI installs the same way.

## Operations

- A dashboard opens on one screen of a few questions in plain words, each one number,
  green or red. Details stay below, closed until needed. A person on duty cannot take in
  twenty graphs at once, and should not have to.
- Every red line is the threshold of an alert, and every alert has a runbook. A tile, an
  alert and its runbook describe one condition.
- A panel or check that shows nothing fails. Silence is not health.
- A check looks at what the screen shows: the same queries over the same time range, not
  only the value now.

## Go

- One module at the repository root, `github.com/WebOleg/settled`. Commands live in
  `cmd/<name>`, packages in `internal/<name>`, one job per package.
- Dependencies are pinned in `go.mod` and `go.sum`. go-ethereum is pinned to the same
  release as the devnet's execution client.
- Errors are wrapped with what was being done:
  `fmt.Errorf("blobtx: compute cell proofs: %w", err)`. Callers branch on sentinel
  errors with `errors.Is`.
- Comments say why, not what.
- Every behaviour has a test, including the bad case. Tests that need a running network
  are commands run by `make`, not `go test`.
- Amounts of ETH are `*big.Int` or `uint256.Int` in wei. Never floats.
- Secrets reach a program through the environment or a file at run time and are never
  printed. The devnet mnemonic is public, and is still handled this way so the code
  path is the same one real keys will take.

## Database

- The schema changes only by numbered migrations embedded in the code
  ([internal/ledger/migrations](internal/ledger/migrations)), applied in order under an
  advisory lock. An applied migration is never edited: each is recorded with its
  sha256, and a changed one stops the next run. A fix comes as a new migration.
- A migration runs while the previous version may still be running, as in a rolling
  deploy (expand and contract): it adds, and what the older version must no longer do
  is refused by the database itself, not left to the order of the deploy's steps.
- The rules that keep money right live in the database: constraints, triggers, and the
  functions the services write through. A bug in a service cannot break them.
- Each service connects as a login that holds only its role; migrations run as the
  owner of the schema.

## Solidity

- Every file uses the exact compiler version (`pragma solidity 0.8.39;`), the latest
  with no known bug. A version change is one commit with the reason.
- The specification comes first, in `docs/design`, with numbered invariants; the
  interface and NatSpec follow it, then the code.
- Libraries are OpenZeppelin, pinned by commit. No copied library code.
- Custom errors carrying the values that caused them; no revert strings.
- State changes before external calls; every function that moves value is guarded
  against reentrancy.
- Every rule has a unit test; every invariant has a fuzz or invariant test named after
  it. Tests run in `make check`.
- Upgradeable contracts keep their state in one ERC-7201 namespace, and the storage
  layout is checked against the one in the repository.
