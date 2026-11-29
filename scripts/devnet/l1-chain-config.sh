#!/usr/bin/env bash
# l1-chain-config.sh <L1 genesis.json>: prints the L1 chain config op-node takes, the
# `config` object of the L1 genesis, not the whole file. op-node decodes it strictly,
# and the genesis generator still writes fields that go-ethereum has removed (for
# example terminalTotalDifficultyPassed). Only the fields of go-ethereum's ChainConfig
# at commit 3dee18e7108c, the version op-node v1.21.0 is built on, are kept; each one
# dropped is named on stderr. Recheck this list when op-node is upgraded. Used by
# l2-init.sh (compose) and scripts/k8s/k8s-l2.sh (the cluster).
set -euo pipefail

genesis="${1:?usage: l1-chain-config.sh <L1 genesis.json>}"
known='["chainId","homesteadBlock","daoForkBlock","daoForkSupport","eip150Block","eip155Block",
  "eip158Block","byzantiumBlock","constantinopleBlock","petersburgBlock","istanbulBlock",
  "muirGlacierBlock","berlinBlock","londonBlock","arrowGlacierBlock","grayGlacierBlock",
  "mergeNetsplitBlock","shanghaiTime","cancunTime","pragueTime","osakaTime","bpo1Time",
  "bpo2Time","bpo3Time","bpo4Time","bpo5Time","amsterdamTime","bogotaTime","ubtTime",
  "terminalTotalDifficulty","depositContractAddress","enableUBTAtGenesis","ethash","clique",
  "blobSchedule"]'
jq -e '.config' "$genesis" >/dev/null || { echo "l1-chain-config: $genesis has no config object" >&2; exit 1; }
dropped="$(jq -r --argjson known "$known" '.config | keys - $known | join(" ")' "$genesis")"
[ -z "$dropped" ] || echo "l1-chain-config: dropped fields op-node does not know: $dropped" >&2
jq --argjson known "$known" '.config | with_entries(select(.key as $k | $known | index($k)))' "$genesis"
