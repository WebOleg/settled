#!/usr/bin/env bash
# Sourced by k8s-up.sh. node_egress_close installs infra/k8s/node/settled-egress.sh and its
# systemd unit on each node of the cluster, enables it, and runs it now: the node
# refuses what leaves it for a public address, from now on and after every restart of
# the node. It pulls from the internal registry on settled-egress, a private address.

node_egress_close() {
  local node
  for node in $("$K8S_BIN/kind" get nodes --name "$K8S_CLUSTER"); do
    docker exec -i "$node" sh -c 'cat > /usr/local/sbin/settled-egress && chmod 0755 /usr/local/sbin/settled-egress' \
      <"$K8S_ROOT/infra/k8s/node/settled-egress.sh"
    docker exec -i "$node" sh -c 'cat > /etc/systemd/system/settled-egress.service && chmod 0644 /etc/systemd/system/settled-egress.service' \
      <"$K8S_ROOT/infra/k8s/node/settled-egress.service"
    docker exec "$node" systemctl daemon-reload
    docker exec "$node" systemctl enable settled-egress.service >/dev/null 2>&1
    docker exec "$node" systemctl restart settled-egress.service
  done
}
