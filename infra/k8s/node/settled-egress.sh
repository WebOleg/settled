#!/bin/sh
# Runs on the kind node (systemd, settled-egress.service, before containerd and the
# kubelet; and again from scripts/k8s/node-egress.sh). What leaves the node, or passes
# through it from a pod, for an address outside the private and local ranges is
# refused: the node reaches the cluster, the cache on settled-egress, Docker's DNS and
# this machine, and nothing on the internet. The chain is made again from nothing each
# time, and the jumps to it are put first.
set -eu

chain=SETTLED-EGRESS
close() { # $1 iptables or ip6tables, then the ranges let through
  ipt="$1"
  shift
  "$ipt" -N "$chain" 2>/dev/null || "$ipt" -F "$chain"
  for r in "$@"; do
    "$ipt" -A "$chain" -d "$r" -j RETURN
  done
  "$ipt" -A "$chain" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  "$ipt" -A "$chain" -j REJECT
  for c in OUTPUT FORWARD; do
    while "$ipt" -D "$c" -j "$chain" 2>/dev/null; do :; done
    "$ipt" -I "$c" 1 -j "$chain"
  done
}

close iptables 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 127.0.0.0/8 169.254.0.0/16
if command -v ip6tables >/dev/null 2>&1 && ip6tables -L >/dev/null 2>&1; then
  close ip6tables ::1/128 fc00::/7 fe80::/10
fi
