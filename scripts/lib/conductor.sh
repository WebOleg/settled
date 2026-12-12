# shellcheck shell=bash
# The sequencers' conductors (infra/k8s/l2/conductor.yaml) and their op-nodes' admin API.
# No network policy opens the conductors' API: each call here goes through
# kubectl port-forward to the one pod, from this machine. Needs scripts/lib/k8s.sh.

# _pf_rpc <ns> <pod> <port> <method> <params>: one JSON-RPC call to a pod's port; prints
# the reply. kubectl itself runs in the background, not a shell around it, so killing it
# frees the port; it picks a free local port and says which, so no two calls share one
# and a reply always comes from the pod asked.
_pf_rpc() {
  local ns="$1" pod="$2" port="$3" method="$4" params="$5" lp="" pf out n=0 log
  log="$(mktemp)"
  kubectl --context "$K8S_CONTEXT" -n "$ns" port-forward "pod/$pod" ":$port" >"$log" 2>&1 &
  pf=$!
  until lp="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$log" | head -1)"; [ -n "$lp" ]; do
    n=$((n + 1))
    if [ "$n" -ge 80 ] || ! kill -0 "$pf" 2>/dev/null; then
      kill "$pf" 2>/dev/null || true
      wait "$pf" 2>/dev/null || true
      echo "conductor: no port-forward to $pod:$port: $(head -c 200 "$log")" >&2
      rm -f "$log"
      return 1
    fi
    sleep 0.25
  done
  n=0
  until out="$(curl -sf -m 10 -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" "http://127.0.0.1:$lp" 2>/dev/null)"; do
    n=$((n + 1))
    if [ "$n" -ge 30 ] || ! kill -0 "$pf" 2>/dev/null; then
      kill "$pf" 2>/dev/null || true
      wait "$pf" 2>/dev/null || true
      rm -f "$log"
      echo "conductor: $method on $pod: no answer" >&2
      return 1
    fi
    sleep 0.5
  done
  kill "$pf" 2>/dev/null || true
  wait "$pf" 2>/dev/null || true
  rm -f "$log"
  if [ "$(jq -r 'has("error")' <<<"$out")" = true ]; then
    echo "conductor: $method on $pod: $(jq -c '.error' <<<"$out")" >&2
    return 1
  fi
  jq -c '.result' <<<"$out"
}

# conductor_rpc <ns> <i> <method> <params>: conductor i.
conductor_rpc() { _pf_rpc "$1" "op-conductor-$2-0" 8547 "$3" "$4"; }
# sequencer_rpc <ns> <i> <method> <params>: op-node i.
sequencer_rpc() { _pf_rpc "$1" "op-node-$2" 9545 "$3" "$4"; }

# conductor_leader <ns>: the index of the conductor that leads; fails if not exactly one.
conductor_leader() {
  local ns="$1" i leaders=()
  for i in 0 1 2; do
    if [ "$(conductor_rpc "$ns" "$i" conductor_leader '[]' || echo error)" = true ]; then leaders+=("$i"); fi
  done
  [ "${#leaders[@]}" = 1 ] || { echo "conductor: leaders: ${leaders[*]:-none}" >&2; return 1; }
  echo "${leaders[0]}"
}

# conductor_leader_wait <ns>: conductor_leader, asked again for up to 60 s: a cluster
# just bootstrapped, or one whose leader just left, elects within a few seconds.
conductor_leader_wait() {
  local ns="$1" t0 l
  t0="$(date +%s)"
  until l="$(conductor_leader "$ns" 2>/dev/null)"; do
    [ $(($(date +%s) - t0)) -lt 60 ] || { conductor_leader "$ns"; return 1; }
    sleep 2
  done
  echo "$l"
}

# conductor_active <ns>: the index of the op-node that sequences; fails if not exactly one.
conductor_active() {
  local ns="$1" i active=()
  for i in 0 1 2; do
    if [ "$(sequencer_rpc "$ns" "$i" admin_sequencerActive '[]' || echo error)" = true ]; then active+=("$i"); fi
  done
  [ "${#active[@]}" = 1 ] || { echo "conductor: sequencing: ${active[*]:-none}" >&2; return 1; }
  echo "${active[0]}"
}

# conductor_form <ns>: forms the cluster, or checks one formed. If no op-node sequences,
# op-node-0, whose conductor started the cluster and leads it alone, starts on its unsafe
# head. Each conductor not yet a member joins as a voter, by the leader; each paused one
# is resumed. Then exactly one conductor leads, its op-node is the one that sequences,
# and the unsafe head moves.
conductor_form() {
  local ns="$1" i m leader active head n0 n1 t0
  if ! active="$(conductor_active "$ns" 2>/dev/null)"; then
    leader="$(conductor_leader_wait "$ns")" || return 1
    [ "$leader" = 0 ] || { echo "conductor: no sequencer sequences and conductor $leader leads, not 0" >&2; return 1; }
    head="$(sequencer_rpc "$ns" 0 optimism_syncStatus '[]' | jq -r '.unsafe_l2.hash')" || return 1
    sequencer_rpc "$ns" 0 admin_startSequencer "[\"$head\"]" >/dev/null || return 1
    echo "conductor: op-node-0 sequences from its unsafe head $head"
  fi
  leader="$(conductor_leader_wait "$ns")" || return 1
  m="$(conductor_rpc "$ns" "$leader" conductor_clusterMembership '[]')" || return 1
  for i in 0 1 2; do
    if ! jq -e --arg id "op-conductor-$i" '.servers[] | select(.id == $id)' <<<"$m" >/dev/null; then
      conductor_rpc "$ns" "$leader" conductor_addServerAsVoter \
        "[\"op-conductor-$i\", \"op-conductor-$i-0.op-conductors.$ns.svc.cluster.local:50050\", $(jq '.version' <<<"$m")]" >/dev/null || return 1
      m="$(conductor_rpc "$ns" "$leader" conductor_clusterMembership '[]')" || return 1
      echo "conductor: op-conductor-$i joined as a voter"
    fi
  done
  [ "$(jq '[.servers[] | select(.suffrage == 0)] | length' <<<"$m")" = 3 ] \
    || { echo "conductor: the cluster is not three voters: $m" >&2; return 1; }
  for i in 0 1 2; do
    if [ "$(conductor_rpc "$ns" "$i" conductor_paused '[]')" = true ]; then
      conductor_rpc "$ns" "$i" conductor_resume '[]' >/dev/null || return 1
      echo "conductor: op-conductor-$i resumed"
    fi
  done
  # After the resume the leader's op-node may take a moment to be the one sequencing.
  t0="$(date +%s)"
  while :; do
    leader="$(conductor_leader_wait "$ns")" || return 1
    active="$(conductor_active "$ns" 2>/dev/null || echo none)"
    [ "$leader" != "$active" ] || break
    [ $(($(date +%s) - t0)) -lt 60 ] || { echo "conductor: conductor $leader leads, op-node $active sequences" >&2; return 1; }
    sleep 2
  done
  n0="$(sequencer_rpc "$ns" "$active" optimism_syncStatus '[]' | jq -r '.unsafe_l2.number')" || return 1
  sleep 6
  n1="$(sequencer_rpc "$ns" "$active" optimism_syncStatus '[]' | jq -r '.unsafe_l2.number')" || return 1
  [ "$n1" -gt "$n0" ] || { echo "conductor: the unsafe head stays at $n0" >&2; return 1; }
  echo "conductor: ok, three voters, op-conductor-$leader leads and op-node-$active sequences, unsafe head $n0 -> $n1"
}
