#!/usr/bin/env bash
# Sourced by the Kubernetes scripts. k8s_tools builds kind, kustomize and kubeconform at
# the versions tools/go.mod pins (scripts/lib/tools.sh). kc is kubectl on the devnet's
# cluster only, never another context.

K8S_ROOT="$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/tools.sh
. "$K8S_ROOT/scripts/lib/tools.sh"
K8S_CLUSTER="settled"
K8S_CONTEXT="kind-$K8S_CLUSTER"
K8S_BIN="$TOOLS_BIN"
# The Kubernetes version of the node image in infra/k8s/kind.yaml, for kubeconform.
K8S_VERSION="1.37.0"
# The schemas kubeconform checks against, pinned to a commit of their repository.
K8S_SCHEMAS="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/e62c03bd5a52fd34ff6ac28d083e2a300e0ae7c1/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json"
export K8S_ROOT K8S_CLUSTER K8S_CONTEXT K8S_BIN K8S_VERSION K8S_SCHEMAS

k8s_tools() {
  tools_build sigs.k8s.io/kind github.com/yannh/kubeconform/cmd/kubeconform sigs.k8s.io/kustomize/kustomize/v5
}

kc() { kubectl --context "$K8S_CONTEXT" "$@"; }

# k8s_made <namespace> <made-by label> <configmap|secret> <name> <kubectl create arguments...>:
# a ConfigMap or a generic Secret made or updated in place, and labelled with the script
# that made it, so its --reset finds it. Its content goes through kubectl's input, never
# its command line.
k8s_made() {
  local ns="$1" label="$2" kind="$3" name="$4" made
  shift 4
  case "$kind" in
    secret) made="$(kc -n "$ns" create secret generic "$name" "$@" --dry-run=client -o yaml)" || return 1 ;;
    *) made="$(kc -n "$ns" create "$kind" "$name" "$@" --dry-run=client -o yaml)" || return 1 ;;
  esac
  kc apply -f - >/dev/null <<<"$made" || return 1
  kc -n "$ns" label "$kind" "$name" "$label" --overwrite >/dev/null
}

# k8s_render <kustomization> <name=index digest...>: the kustomization built, for the
# cluster's internal registry only (scripts/lib/supply.sh, sourced by the caller): each
# image built here, named without a digest and pushed with the given index, signed with
# its SBOM and provenance and pinned by its own digest; each third-party image, pinned
# by digest, promoted and named by its reference in the internal registry. The result is
# held to every rule cmd/k8s-lint checks, with the internal registry as the only one
# allowed, and printed for kubectl apply. The manifests keep the third-party references,
# which check-vuln checks; what the cluster gets names no other registry.
# registry_local comes from scripts/k8s/registry.sh.
# shellcheck disable=SC2154
k8s_render() {
  local dir="$1" rendered p name d pins="" map="" ref to
  shift
  # Here, not in the subshells below, so cosign is built and the key checked once.
  supply_up || return 1
  rendered="$("$K8S_BIN/kustomize" build "$dir")" || return 1
  for p in "$@"; do
    name="${p%%=*}"
    d="$(supply_built "$name" "${p#*=}")" || return 1
    pins="$pins $name=$d"
  done
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    to="$(supply_promote "$ref")" || return 1
    map="$map $ref>$to"
  done < <(awk '/^ *(- )?image: [^ ]+@sha256:[0-9a-f]+$/ { sub(/^ *(- )?image: /, ""); print }' <<<"$rendered" | grep -v "^$registry_local/" | sort -u)
  # Each line "image: <reference>" (or "- image:") whose reference was promoted, or was built here and
  # pushed, gets its reference in the internal registry; nothing else changes.
  rendered="$(awk -v reg="$registry_local" -v pins="$pins" -v map="$map" '
    BEGIN {
      n = split(pins, p, " "); for (i = 1; i <= n; i++) { split(p[i], kv, "="); d[kv[1]] = kv[2] }
      n = split(map, m, " "); for (i = 1; i <= n; i++) { split(m[i], kv, ">"); to[kv[1]] = kv[2] }
    }
    {
      if (match($0, /^ *(- )?image: [^ ]+$/)) {
        pre = $0; sub(/image: .*/, "", pre)
        ref = $0; sub(/^ *(- )?image: /, "", ref)
        if (ref in to) { print pre "image: " to[ref]; next }
        if (index(ref, reg "/") == 1) { name = substr(ref, length(reg) + 2); if (name in d) { print pre "image: " ref "@" d[name]; next } }
      }
      print
    }' <<<"$rendered")" || return 1
  go run ./cmd/k8s-lint -registries "$registry_local" <<<"$rendered" >/dev/null || {
    go run ./cmd/k8s-lint -registries "$registry_local" <<<"$rendered" | head -10 >&2
    return 1
  }
  printf '%s\n' "$rendered"
}

# k8s_apply <manifests>: kubectl apply, but a Job that has completed is left as it is:
# it has done its work once, and its pod template cannot change, so a new image
# reference for it (a promotion) would fail the whole apply.
k8s_apply() {
  local complete
  complete="$(kc get jobs -A -o json | jq -r '.items[] | select((.status.succeeded // 0) > 0) | "\(.metadata.namespace)/\(.metadata.name)"' | tr '\n' ' ')" || return 1
  awk -v complete=" $complete" '
    function flush() {
      if (buf != "" && !(job && index(complete, " " ns "/" nm " "))) printf "%s", buf
      buf = ""; job = 0; ns = ""; nm = ""
    }
    /^---$/ { flush(); buf = $0 "\n"; next }
    {
      buf = buf $0 "\n"
      if ($0 == "kind: Job") job = 1
      if (nm == "" && $0 ~ /^  name: /) { nm = $0; sub(/^  name: /, "", nm) }
      if ($0 ~ /^  namespace: /) { ns = $0; sub(/^  namespace: /, "", ns) }
    }
    END { flush() }' <<<"$1" | kc apply -f - >/dev/null
}

# k8s_rollout <namespace> <timeout> <statefulset...>: waits for each StatefulSet to run
# its newest revision, ready. A pod of an older revision that is not ready is deleted
# first: with the default OrderedReady policy the controller does not replace a pod that
# never becomes ready, so a fix to a crashing pod would otherwise never roll out.
k8s_rollout() {
  local ns="$1" timeout="$2" s want have ready n
  shift 2
  for s in "$@"; do
    # The controller has seen the newest spec once its observed generation reaches it.
    n=0
    until [ "$(kc -n "$ns" get statefulset "$s" -o jsonpath='{.status.observedGeneration} {.metadata.generation}' | awk '{print ($1 >= $2)}')" = 1 ]; do
      n=$((n + 1)); [ "$n" -lt 30 ] || { echo "k8s: the controller has not seen $s's spec" >&2; return 1; }
      sleep 1
    done
    want="$(kc -n "$ns" get statefulset "$s" -o jsonpath='{.status.updateRevision}')" || return 1
    have="$(kc -n "$ns" get pod "$s-0" -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null || true)"
    ready="$(kc -n "$ns" get pod "$s-0" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    # The controller may have removed the pod itself in the meantime: that is no error.
    if [ -n "$have" ] && [ "$have" != "$want" ] && [ "$ready" != True ]; then
      kc -n "$ns" delete pod "$s-0" --wait=false --ignore-not-found >/dev/null || return 1
    fi
    if ! kc -n "$ns" rollout status "statefulset/$s" --timeout="$timeout" >/dev/null; then
      kc -n "$ns" logs "$s-0" --all-containers --tail=20 >&2 || true
      echo "k8s: $s in $ns is not ready" >&2
      return 1
    fi
  done
}
