SHELL := /bin/bash
.DEFAULT_GOAL := help

.PHONY: help up down status reset obs-up obs-check obs-password alert-drill check check-docs check-images check-k8s check-shell check-secrets check-go check-contracts check-bridge check-vuln contracts-snapshot contracts-slither-record l1-up l1-check l1-blob-check l1-logs l1-reset l2-keys l2-fund l2-verify l2-up l2-check l2-games l2-deposit l2-withdraw l2-load l2-logs l2-reset vault-deploy vault-verify vault-upgrade vault-timelock-move vault-payer vault-payer-rotate vault-check vault-reset bridge-up bridge-check suspense-list withdrawal-check deposit-check bridge-drill bridge-logs bridge-reset k8s-up k8s-check k8s-down k8s-l1-check k8s-l2-check e2e drill-forced-tx drill-bad-proposal drill-verifier-rebuild l2-fork-check l2-upgrade kona-check kona-prestate drill-kona-game drill-kona-step drill-sequencer-failover

# The devnet runs on the local Kubernetes cluster (docs/design/kubernetes.md); kubectl
# only ever on its context.
KC := kubectl --context kind-settled
PROM_IMAGE := prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06
# Foundry v1.10.1: the arm64 image of v1.10.0 shipped forge, cast and chisel as 434 KB
# stubs, and the lint of v1.9.0 counted every assembly block as an external call
# (contracts/README.md).
FOUNDRY_IMAGE := ghcr.io/foundry-rs/foundry:v1.10.1@sha256:477ed6a2574fcec250633915433201994a92dc7476697cda02adf684d9b42092
AM_IMAGE := prom/alertmanager:v0.35.1@sha256:4e3d029e69c7f61dd53a2b31a3dc427a2b81736cffca185c0854075e07969e36
STEP := $(MAKE) --no-print-directory

help: ## List the targets
	@awk 'BEGIN { FS = ":.*## " } /^[a-z0-9-]+:.*## / { printf "  %-14s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

up: ## Start the whole devnet on the local Kubernetes cluster from any state, in order, and check each part
	@$(STEP) k8s-up
	@$(STEP) l1-up
	@$(STEP) l1-check
	@$(STEP) l2-keys
	@$(STEP) l2-up
	@$(STEP) l2-verify
	@$(STEP) l2-check
	@$(STEP) bridge-up
	@$(STEP) obs-up
	@$(STEP) obs-check
	@echo "up: ok"

down: ## Stop the cluster's node and keep all data; make up starts it again
	@scripts/k8s/k8s-down.sh --stop

status: ## One look at services, heads and operator balances, without waiting
	@scripts/devnet/status.sh

reset: ## Delete the cluster and with it chain data, metrics, the ledger and the deployment; role keys and the image caches are kept
	@scripts/k8s/k8s-down.sh
	@scripts/k8s/k8s-l2.sh --forget
	@scripts/contracts/vault-deploy.sh --reset
	@scripts/observability/obs-init.sh --reset
	@scripts/bridge/bridge-init.sh --reset

check: check-docs check-images check-k8s check-shell check-secrets check-go check-contracts check-bridge check-vuln ## Run every local check

check-docs: ## Formatting and documentation rules on every tracked file
	@scripts/check-docs.sh

check-images: ## Every container image pinned by digest; every image built here gets all its packages
	@scripts/check-images.sh

check-k8s: ## Kubernetes manifests: each kustomization builds, valid for the cluster's version, and holds to the repository's rules
	@scripts/check-k8s.sh

check-shell: ## shellcheck on every tracked shell script
	@files="$$(git ls-files '*.sh')"; \
	if [ -n "$$files" ]; then shellcheck $$files && echo "check-shell: ok"; \
	else echo "check-shell: no shell scripts"; fi

check-secrets: ## gitleaks on the full git history, findings redacted
	@gitleaks git --redact --no-banner --log-level warn . && echo "check-secrets: ok"

check-contracts: ## forge fmt, build and lint without findings, tests, gas, Halmos and Slither
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/check.sh

contracts-snapshot: ## Record the gas of the unit tests in contracts/.gas-snapshot, for review
	@mkdir -p .cache/foundry
	@docker run --rm -u "$$(id -u):$$(id -g)" -e HOME=/cache -v "$(CURDIR)/.cache/foundry:/cache" \
	  -v "$(CURDIR)/contracts:/work" -w /work --entrypoint forge $(FOUNDRY_IMAGE) snapshot --match-path 'test/unit/*'
	@# forge writes the file without a final newline, which check-docs requires of every file.
	@[ -z "$$(tail -c 1 contracts/.gas-snapshot)" ] || echo >> contracts/.gas-snapshot

contracts-slither-record: ## Record Slither's findings in contracts/slither.db.json, once each is reviewed
	@scripts/contracts/slither.sh --record

check-go: ## gofmt, go vet and go test on every Go package; the ledger's tests against a throwaway PostgreSQL
	@scripts/check-go.sh

check-bridge: ## The deposit indexer and the withdrawal payer end to end on anvil: reorgs, crashes, two payers, a fee rise, suspense
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/check-bridge.sh

check-vuln: ## Known vulnerabilities in the Go module, its tools and every image; the makers' signatures where they sign
	@scripts/check-vuln.sh

l1-up: ## Start the local L1 on the cluster: its genesis made by a Job, geth, the beacon node and the validator; needs k8s-up
	@scripts/k8s/k8s-l1.sh

l1-check: ## Show that the local L1 answers, advances and agrees across layers
	@scripts/devnet/l1-check.sh

l1-blob-check: ## Send one blob transaction on the local L1 and wait for its inclusion
	@scripts/devnet/l1-blob-check.sh

l1-logs: ## Follow the logs of the local L1
	@$(KC) -n settled-l1 logs -f --tail 50 --prefix -l app.kubernetes.io/name --max-log-requests 10

l1-reset: ## Delete the L1 and its volumes, for a new genesis; the L2 and what depends on it must be reset too
	@scripts/k8s/k8s-l1.sh --reset

l2-keys: ## Create the missing L2 operator keys (one per role) and list role addresses
	@go run ./cmd/l2-keys

l2-fund: ## Top up the L2 operator accounts that pay gas on the local L1
	@scripts/devnet/l2-fund.sh

l2-verify: ## Check the deployed L2 contracts on the L1: owners, operators, parameters
	@go run ./cmd/l2-verify

l2-up: ## Start the L2 on the cluster: its contracts deployed by a Job once, the sequencer, batcher, verifier and proposer; needs l1-up and l2-keys
	@scripts/k8s/k8s-l2.sh

l2-check: ## Show that the L2 advances, its batches reach the L1 as blobs, and the verifier agrees
	@scripts/devnet/l2-check.sh

l2-upgrade: ## Move every L2 node to the release the manifests pin, verifier first, one at a time, each shown in step (docs/upgrades/node-release.md)
	@scripts/upgrades/l2-node-upgrade.sh

l2-fork-check: ## Show the Karst hard fork, scheduled 1200 s after genesis, activate on both nodes, upgrade the system contracts (docs/upgrades/karst.md)
	@go run ./cmd/l2-fork-check

kona-check: ## kona, patched for the devnet's L1, with the L2's configs: its registry's tests, and its rollup config the same as op-node's (docs/faultproofs/kona.md)
	@scripts/faultproofs/kona-prestate.sh --check

kona-prestate: ## kona-client for the L2 and its absolute prestate, built reproducibly in Docker (linux/amd64); results in .devnet/kona
	@scripts/faultproofs/kona-prestate.sh

drill-kona-game: ## Drill: type 9 registered with kona's prestate, op-challenger up, a wrong super root by anyone loses to the challenger (docs/faultproofs/game.md)
	@scripts/drills/kona-game.sh

drill-sequencer-failover: ## Drill: the leading sequencer's machine lost; another conductor takes the lead with no block replaced, and the lost one rejoins (docs/drills/sequencer-failover.md)
	@scripts/drills/sequencer-failover.sh

drill-kona-step: ## Drill: a true root disputed down to the last level, where op-challenger's step() runs kona's instruction on the L1 MIPS VM (docs/faultproofs/game.md)
	@scripts/drills/kona-step.sh

l2-games: ## Check the proposer's dispute games against roots recomputed from the verifier
	@go run ./cmd/l2-games --wait 15m

l2-deposit: ## Deposit 1 ETH from the L1 to the L2 and account for every wei
	@scripts/devnet/l2-deposit.sh

l2-withdraw: ## Withdraw 0.1 ETH from the L2 to the L1: start, prove, finalize, every wei checked
	@scripts/devnet/l2-withdraw.sh

l2-load: ## Send 50 transfers a second to the L2 for 2 minutes; measure inclusion and safe latency
	@scripts/devnet/l2-load.sh

l2-logs: ## Follow the logs of the L2 services
	@$(KC) -n settled-l2 logs -f --tail 50 --prefix -l app.kubernetes.io/name --max-log-requests 10

l2-reset: ## Delete the L2, its chain data, the vault record and the ledger (keys kept); the L1 deployment goes with the L2
	@scripts/k8s/k8s-obs.sh --reset
	@scripts/k8s/k8s-bridge.sh --reset
	@scripts/k8s/k8s-l2.sh --reset
	@scripts/contracts/vault-deploy.sh --reset

vault-deploy: ## Deploy the vault to the L2 behind a timelock and a proxy; once per L2
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/vault-deploy.sh

vault-verify: ## Check the vault on the L2 against the repository: code, roles, delays, configuration
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/build.sh
	@go run ./cmd/vault-verify

vault-upgrade: ## Upgrade the vault to the code the repository builds, through the timelock
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/build.sh
	@go run ./cmd/vault-upgrade

vault-timelock-move: ## Move the vault's admin to a new timelock whose canceller is a separate key, through both delays
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/vault-timelock-move.sh

vault-payer: ## Give the withdrawal payer its key in kms-dev with the vault's operator role, through the timelock; bridge-up and vault-deploy do it too
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/vault-payer.sh

vault-payer-rotate: ## Replace the payer's key: a new one in kms-dev gets the operator role, the old one loses it; the signer starts again on it
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/vault-payer.sh -rotate
	@$(KC) -n settled-bridge rollout restart statefulset/withdrawal-signer >/dev/null
	@$(KC) -n settled-bridge rollout status statefulset/withdrawal-signer --timeout=300s >/dev/null
	@echo "vault-payer-rotate: ok"

vault-check: ## Run the vault's rules on the L2 with real transactions and account for every wei
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/vault-check.sh

vault-reset: ## Forget the vault deployment and keep its keys, for a new L2
	@scripts/contracts/vault-deploy.sh --reset

bridge-up: ## Start the ledger's PostgreSQL and kms-dev, migrate the ledger, deploy the vault on a new L2, give the payer its key in kms-dev, start the indexer, signer and payer; needs l2-up
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/k8s/k8s-bridge.sh

bridge-check: ## Reconcile the ledger with the chain, read independently: every final deposit posted, to the wei
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/contracts/build.sh
	@go run ./cmd/bridge-check

suspense-list: ## The payments in suspense not yet explained, and the proposals waiting for a second operator
	@go run ./cmd/suspense -db 'postgres://auditor@127.0.0.1:15432/ledger?sslmode=disable' -db-password-file .devnet/bridge/auditor.txt list

withdrawal-check: ## A real withdrawal through the payer: deposit, credited, requested, held, paid, settled at finality; about a quarter of an hour
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/bridge/withdrawal-check.sh

deposit-check: ## Deposit 0.1 ETH to the vault and follow it: held at once, credited at finality; about 6 minutes
	@FOUNDRY_IMAGE=$(FOUNDRY_IMAGE) scripts/bridge/deposit-check.sh

bridge-drill: ## Stop the ledger's PostgreSQL, see DepositIndexerStale fire and reach Alertmanager, start it, see it clear
	@scripts/bridge/bridge-drill.sh

drill-forced-tx: ## Drill: move L2 funds through the L1 alone, past the sequencer (docs/drills/forced-tx.md)
	@scripts/drills/forced-tx.sh

drill-bad-proposal: ## Drill: a wrong dispute game made with the proposer's key, found and blacklisted by the guardian in time (docs/drills/bad-proposal.md)
	@scripts/drills/bad-proposal.sh

drill-verifier-rebuild: ## Drill: the verifier wiped and rebuilt from the L1 with peer-to-peer off, block for block (docs/drills/verifier-rebuild.md)
	@scripts/drills/verifier-rebuild.sh

bridge-logs: ## Follow the logs of the deposit indexer, the withdrawal signer and payer, and the ledger's PostgreSQL
	@$(KC) -n settled-bridge logs -f --tail 50 --prefix -l app.kubernetes.io/name --max-log-requests 10

k8s-up: ## Start the devnet's local Kubernetes cluster (kind): restricted Pod Security, default-deny networking, one internal registry, only signed images admitted
	@scripts/k8s/k8s-up.sh

k8s-check: ## Show the cluster refuses privileged and root pods, unsigned images and traffic no policy allows, and allows what one does
	@scripts/k8s/k8s-check.sh

k8s-l1-check: ## Show the L1 on Kubernetes passes l1-check, finalizes, takes a blob, runs unprivileged and survives losing every pod
	@scripts/k8s/k8s-l1-check.sh

k8s-l2-check: ## Show the L2 on Kubernetes passes l2-check on the cluster's L1, runs unprivileged and is closed to other namespaces
	@scripts/k8s/k8s-l2-check.sh

e2e: ## The devnet end to end on a new cluster: make up, isolation, the ledger reconciled, a deposit, a withdrawal, the drills, the fault proofs; CI runs the chain and the fault proofs at once (scripts/k8s/e2e.sh --part)
	@scripts/k8s/e2e.sh

k8s-down: ## Delete the devnet's local Kubernetes cluster and everything in it; the image caches are kept
	@scripts/k8s/k8s-down.sh

bridge-reset: ## Delete the bridge, the ledger and kms-dev's keys; passwords, access keys and the payer's key are made again at the next bridge-up
	@scripts/k8s/k8s-bridge.sh --reset
	@scripts/bridge/bridge-init.sh --reset

obs-up: ## Start Prometheus, Alertmanager, Grafana and the vault exporter on the cluster; needs l1-up, l2-up and bridge-up
	@docker run --rm --entrypoint promtool -v "$(CURDIR)/infra/observability:/c:ro" $(PROM_IMAGE) check config /c/prometheus.yml
	@docker run --rm --entrypoint amtool -v "$(CURDIR)/infra/observability:/c:ro" $(AM_IMAGE) check-config /c/alertmanager.yml
	@scripts/k8s/k8s-obs.sh

obs-check: ## Show that every target is scraped, every panel has data and every alert rule matches its tile
	@scripts/observability/obs-check.sh

alert-drill: ## Stop the batcher, see its alerts fire and reach Alertmanager, start it, see them clear
	@scripts/observability/alert-drill.sh

obs-password: ## Copy the Grafana admin password to the clipboard, without printing it
	@tr -d '[:space:]' < .devnet/observability/grafana-admin.txt | pbcopy && echo "obs-password: copied"
