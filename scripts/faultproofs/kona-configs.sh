#!/usr/bin/env bash
# kona-configs.sh <dir>: writes the devnet L2's custom configs for kona-registry into
# <dir>, from what make up recorded in .devnet/l2: chainList.json, configs.json and
# depsets.json in the Superchain Registry's form (the rollup config op-node runs, the
# L1 contracts' addresses), and l1Configs.json, the local L1's chain config in the form
# of a genesis file's "config", the same op-node is given. The chain is named
# settled-devnet; its group, settled, is on the local L1.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
out="${1:?usage: kona-configs.sh <dir>}"
d=.devnet/l2
r="$d/deployer/rollup.json"
a="$d/deployer/l1-addresses.json"
l1cfg="$d/sequencer/l1-chain-config.json"
for f in "$r" "$a" "$l1cfg"; do
  [ -f "$f" ] || { echo "kona-configs: no $f; make up first"; exit 1; }
done
mkdir -p "$out"
name=settled-devnet
l2="$(jq -r '.l2_chain_id' "$r")"
l1="$(jq -r '.l1_chain_id' "$r")"
[ "$(jq -r '.chainId' "$l1cfg")" = "$l1" ] || { echo "kona-configs: $l1cfg is not the config of L1 $l1"; exit 1; }

jq -n --arg n "$name" --argjson id "$l2" '[{name: $n, identifier: "settled/\($n)", chainId: $id,
  rpc: ["http://127.0.0.1:18545"], explorers: [], governedByOptimism: false, dataAvailabilityType: "eth-da",
  parent: {type: "L2", chain: "settled"}, faultProofs: {status: "permissionless"}}]' >"$out/chainList.json"

jq -n --arg n "$name" --argjson l1 "$l1" --slurpfile r "$r" --slurpfile a "$a" '
  ($r[0]) as $r | ($a[0]) as $a
  | ["regolith", "canyon", "delta", "ecotone", "fjord", "granite", "holocene", "pectra_blob_schedule",
     "isthmus", "jovian", "karst", "lagoon"] as $forks
  | ([$forks[] | "\(.)_time" as $k | select($r[$k] != null) | {key: $k, value: $r[$k]}] | from_entries) as $hf
  | {superchains: [{name: "settled",
      config: {name: "Settled", l1: {chain_id: $l1, public_rpc: "http://127.0.0.1:8545", explorer: ""},
        hardforks: ($hf | del(.regolith_time, .pectra_blob_schedule_time, .lagoon_time)),
        superchain_config_addr: ($a.SuperchainConfigProxy // null), op_contracts_manager_proxy_addr: null},
      chains: [{Name: $n, PublicRPC: "http://127.0.0.1:18545", SequencerRPC: "http://127.0.0.1:18545", Explorer: "",
        GovernedByOptimism: false, SuperchainTime: 0, DataAvailabilityType: "eth-da",
        l2_chain_id: $r.l2_chain_id, batch_inbox_address: $r.batch_inbox_address, block_time: $r.block_time,
        seq_window_size: $r.seq_window_size, max_sequencer_drift: $r.max_sequencer_drift, GasPayingToken: null,
        hardfork_configuration: $hf, optimism: $r.chain_op_config, alt_da: null, genesis: $r.genesis,
        Roles: {SystemConfigOwner: null, ProxyAdminOwner: null, Guardian: null, Challenger: null, Proposer: null,
          UnsafeBlockSigner: null, BatchSubmitter: null},
        Addresses: {AddressManager: null, L1CrossDomainMessengerProxy: null, L1Erc721BridgeProxy: null,
          L1StandardBridgeProxy: ($a.L1StandardBridgeProxy // null), L2OutputOracleProxy: null,
          OptimismMintableErc20FactoryProxy: null, OptimismPortalProxy: $r.deposit_contract_address,
          SystemConfigProxy: $r.l1_system_config_address, ProxyAdmin: null,
          SuperchainConfig: ($a.SuperchainConfigProxy // null), AnchorStateRegistryProxy: ($a.AnchorStateRegistryProxy // null),
          DelayedWethProxy: null, DisputeGameFactoryProxy: ($a.DisputeGameFactoryProxy // null), FaultDisputeGame: null,
          Mips: null, PermissionedDisputeGame: null, PreimageOracle: null, DataAvailabilityChallenge: null}}]}]}' >"$out/configs.json"

jq -n --arg id "$l2" '[{dependencies: {($id): {}}, overrideMessageExpiryWindow: null}]' >"$out/depsets.json"
jq '[.]' "$l1cfg" >"$out/l1Configs.json"
echo "kona-configs: L2 $l2 ($name) on L1 $l1, forks $(jq -r '.superchains[0].chains[0].hardfork_configuration | keys | map(sub("_time$"; "")) | join(" ")' "$out/configs.json")"
