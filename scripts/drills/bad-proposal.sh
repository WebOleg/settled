#!/usr/bin/env bash
# Drill: a wrong proposal, blacklisted by the guardian (docs/drills/bad-proposal.md). With
# the proposer's key, as a stolen key or a broken proposer would, a dispute game is
# created whose root claims the verifier's safe block with a wrong output root
# (cmd/l2-bad-game). The game resolves for the proposer at once and would count as final
# after the registry's finality delay, 30 s here. The check of every game
# (cmd/l2-games) finds it wrong; the same command, as the guardian, blacklists it in the
# AnchorStateRegistry before the delay ends; then the registry holds its claim invalid,
# for good, and the check passes with the game shown blacklisted. The proposer service
# is stopped while its key is used here, since they share its nonces, and started again
# on any exit.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
ns=settled-l2
fail() { echo "bad-proposal: FAIL: $*"; exit 1; }
bin="$(mktemp -d)"
restart() {
  kc -n "$ns" scale statefulset/op-proposer --replicas=1 >/dev/null 2>&1 || true
  rm -rf "$bin"
}
trap restart EXIT

# Built first, so the response is not slowed by a compile inside the 30 s.
go build -o "$bin/" ./cmd/l2-bad-game ./cmd/l2-games

echo "== Before =="
"$bin/l2-games" -last 3 >"$bin/before.txt" 2>&1 || { cat "$bin/before.txt"; fail "the proposer's games do not check out before the drill"; }
tail -1 "$bin/before.txt"
kc -n "$ns" scale statefulset/op-proposer --replicas=0 >/dev/null || fail "could not stop op-proposer"
kc -n "$ns" wait --for=delete pod/op-proposer-0 --timeout=120s >/dev/null 2>&1 || true
echo "proposer         op-proposer stopped; its key is used by hand"

echo
echo "== The wrong game =="
"$bin/l2-bad-game" || fail "could not create the wrong game"
t0="$(date +%s)"

echo
echo "== Detected =="
if "$bin/l2-games" -last 1 >"$bin/detect.txt" 2>&1; then
  cat "$bin/detect.txt"
  fail "the check passed a wrong game"
fi
sed -n '/game/,$p' "$bin/detect.txt"
echo "detected         $(($(date +%s) - t0)) s after the game was created"

echo
echo "== Blacklisted by the guardian =="
"$bin/l2-games" -last 1 -blacklist >"$bin/answer.txt" 2>&1 || { cat "$bin/answer.txt"; fail "the guardian did not blacklist the game in time"; }
sed -n '/game/,$p' "$bin/answer.txt"
echo "answered         $(($(date +%s) - t0)) s after the game was created"

echo
echo "== After the finality delay =="
sleep 35
"$bin/l2-games" -last 1 >"$bin/after.txt" 2>&1 || { cat "$bin/after.txt"; fail "the blacklisted game fails the check"; }
grep -E 'blacklisted' "$bin/after.txt" | head -1 | sed 's/^ */still            /'
kc -n "$ns" scale statefulset/op-proposer --replicas=1 >/dev/null || fail "could not start op-proposer"
k8s_rollout "$ns" 180s op-proposer || fail "op-proposer is not ready"
trap - EXIT
rm -rf "$bin"
echo "proposer         op-proposer started again"
echo "bad-proposal: ok"
