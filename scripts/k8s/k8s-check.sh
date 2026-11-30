#!/usr/bin/env bash
# Shows that the devnet's cluster enforces its rules, by trying to break them:
# - Pod Security: in each of the devnet's namespaces, and in a new namespace with no
#   label of its own (the cluster's default), a privileged pod and a pod that may run as
#   root are refused by the API server; a pod that holds to the restricted standard is
#   admitted.
# - Network policies: a server and a client in the bridge's namespace cannot reach each
#   other; with a policy that names both ends and the port, they can, by the server's
#   name, so DNS works too; a client in the L1's namespace still cannot.
# - Admission: in each of the devnet's namespaces, a pod whose image is the same
#   PostgreSQL copied into the internal registry without a signature is refused, and so
#   is a pod that names it on Docker Hub, which no policy covers.
# - The node: it reaches nothing on the internet, and pulls from the internal registry
#   and from no other.
# The probes run the PostgreSQL image the ledger runs, promoted into the internal
# registry, as its unprivileged user, and are removed at the end, whatever happens.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
fail() { echo "k8s-check: FAIL: $*"; exit 1; }
upstream="$(sed -n 's/^ *image: *\(postgres:[^ ]*@sha256:[0-9a-f]\{64\}\) *$/\1/p' infra/k8s/bridge/postgres.yaml)"
[ -n "$upstream" ] || fail "no pinned PostgreSQL image in infra/k8s/bridge/postgres.yaml"
# cosign and the key, in this shell: supply_promote runs in a subshell below.
supply_up || fail "could not build cosign or read the devnet's key"
image="$(supply_promote "$upstream")" || fail "could not promote $upstream"
probe_ns="settled-psa-probe"
cleanup() {
  kc -n settled-bridge delete pod,service,networkpolicy -l settled/probe=k8s-check --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kc -n settled-l1 delete pod -l settled/probe=k8s-check --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kc delete namespace "$probe_ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

server="$(kc version -o json | jq -r '.serverVersion.gitVersion')"
echo "cluster          $K8S_CONTEXT, Kubernetes $server, $(kc get nodes --no-headers | awk '{print $2}' | sort | uniq -c | tr -s ' ' | sed 's/^ //') node(s)"

# pod NAME LABEL SECURITY: a pod manifest of the probe image. SECURITY is restricted,
# privileged or root.
pod() {
  local name="$1" role="$2" kind="$3" psc csc
  psc='runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, fsGroup: 70, seccompProfile: {type: RuntimeDefault}'
  csc='allowPrivilegeEscalation: false, readOnlyRootFilesystem: false, capabilities: {drop: [ALL]}'
  case "$kind" in
    privileged) csc='privileged: true' ;;
    root) psc='seccompProfile: {type: RuntimeDefault}'; csc='allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}' ;;
  esac
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $name
  labels: {settled/probe: k8s-check, settled/role: $role}
spec:
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext: {$psc}
  containers:
    - name: probe
      image: $image
      securityContext: {$csc}
      resources: {requests: {cpu: 10m, memory: 64Mi}, limits: {memory: 256Mi}}
      env:
        - {name: POSTGRES_HOST_AUTH_METHOD, value: trust}
        - {name: PGDATA, value: /data/pg}
      readinessProbe:
        exec: {command: [pg_isready, -q, -h, 127.0.0.1]}
        periodSeconds: 2
      volumeMounts: [{name: data, mountPath: /data}]
  volumes: [{name: data, emptyDir: {}}]
YAML
}

echo
echo "== Pod Security =="
kc create namespace "$probe_ns" >/dev/null
for ns in settled-l1 settled-l2 settled-bridge settled-obs "$probe_ns"; do
  for kind in privileged root; do
    if out="$(pod "psa-$kind" probe "$kind" | kc -n "$ns" apply --dry-run=server -f - 2>&1)"; then
      fail "$ns admitted a $kind pod"
    fi
    case "$out" in *'violates PodSecurity "restricted'*) ;; *) fail "$ns refused a $kind pod, but not under Pod Security: $out" ;; esac
  done
  pod psa-ok probe restricted | kc -n "$ns" apply --dry-run=server -f - >/dev/null 2>&1 || fail "$ns refused a pod that holds to the restricted standard"
  label="$( [ "$ns" = "$probe_ns" ] && echo "no label, the cluster's default" || echo "its label" )"
  echo "pod security     $ns ($label): privileged and root refused, restricted admitted"
done

echo
echo "== Network policies =="
pod np-server server restricted | kc -n settled-bridge apply -f - >/dev/null
kc -n settled-bridge apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Service
metadata: {name: np-server, labels: {settled/probe: k8s-check}}
spec:
  selector: {settled/probe: k8s-check, settled/role: server}
  ports: [{port: 5432, targetPort: 5432}]
YAML
pod np-client client restricted | kc -n settled-bridge apply -f - >/dev/null
pod np-client client restricted | kc -n settled-l1 apply -f - >/dev/null
for ns in settled-bridge settled-l1; do
  kc -n "$ns" wait --for=condition=Ready pod -l settled/probe=k8s-check --timeout=180s >/dev/null || fail "the probes in $ns are not ready"
done
reach() { kc -n "$1" exec np-client -- pg_isready -q -h "$2" -p 5432 -t 3 >/dev/null 2>&1; }
ip="$(kc -n settled-bridge get pod np-server -o jsonpath='{.status.podIP}')"
name="np-server.settled-bridge.svc.cluster.local"
if reach settled-bridge "$ip"; then fail "the client reached the server with no policy allowing it"; fi
echo "network          settled-bridge: client to server $ip:5432 refused by the default"
kc -n settled-bridge apply -f - >/dev/null <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: np-client-to-server, labels: {settled/probe: k8s-check}}
spec:
  podSelector: {matchLabels: {settled/probe: k8s-check, settled/role: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {settled/probe: k8s-check, settled/role: server}}}]
      ports: [{protocol: TCP, port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: np-server-from-client, labels: {settled/probe: k8s-check}}
spec:
  podSelector: {matchLabels: {settled/probe: k8s-check, settled/role: server}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {settled/probe: k8s-check, settled/role: client}}}]
      ports: [{protocol: TCP, port: 5432}]
YAML
ok=0
for _ in $(seq 1 15); do
  if reach settled-bridge "$name"; then ok=1; break; fi
  sleep 2
done
[ "$ok" = 1 ] || fail "the client could not reach $name with a policy allowing it"
echo "network          settled-bridge: client to $name allowed by the policy naming both ends"
if reach settled-l1 "$ip"; then fail "a client in settled-l1 reached the bridge's server"; fi
if reach settled-l1 "$name"; then fail "a client in settled-l1 reached the bridge's server by name"; fi
echo "network          settled-l1: client to the bridge's server still refused"

echo
echo "== Admission =="
# The same PostgreSQL, copied from the cache into the internal registry under a name of
# its own and never signed.
unsigned="$registry_local/admission-probe/unsigned@${image#*@}"
out="$(supply_cosign ro copy --allow-http-registry --force "settled-registry:5000/library/postgres@${image#*@}" "${unsigned%@*}:probe" 2>&1)" \
  || fail "could not copy the unsigned probe image: $(printf '%s' "$out" | tail -3)"
for ns in settled-l1 settled-l2 settled-bridge settled-obs; do
  for ref in "$unsigned" "$(makers_full "$upstream")"; do
    if out="$(pod psa-ok probe restricted | sed "s#image: $image#image: $ref#" | kc -n "$ns" apply --dry-run=server -f - 2>&1)"; then
      fail "$ns admitted $ref"
    fi
    case "$ref:$out" in
      "$unsigned":*'denied the request'*'no signatures found'*) ;;
      *:*'denied the request'*'no matching policies'*) [ "$ref" != "$unsigned" ] || fail "$ns refused $ref, but not for its signature: $out" ;;
      *) fail "$ns refused $ref, but not by policy-controller: $out" ;;
    esac
  done
  echo "admission        $ns: unsigned refused, Docker Hub's refused (no policy matches it), signed admitted"
done

echo
echo "== The node =="
# Nothing on the internet, the internal registry yes (infra/k8s/node/settled-egress.sh,
# scripts/k8s/registry.sh).
node="$K8S_CLUSTER-control-plane"
out="$(docker exec "$node" curl -sS -o /dev/null -m 8 -w '%{http_code}' https://example.com 2>&1 || true)"
case "$out" in *000*|*"Connection refused"*|*"Couldn't connect"*) ;; *) fail "the node reached example.com: $out" ;; esac
docker exec "$node" systemctl is-enabled settled-egress.service >/dev/null || fail "the node's egress rule is not enabled at boot"
docker exec "$node" crictl pull "$image" >/dev/null || fail "the node could not pull $image from the internal registry"
if docker exec "$node" crictl pull "$(makers_full "$upstream")" >/dev/null 2>&1; then
  fail "the node pulled $upstream from Docker Hub"
fi
echo "node             refuses the internet (example.com); pulls from the internal registry, not from Docker Hub"
echo "k8s-check: ok"
