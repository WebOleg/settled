#!/usr/bin/env bash
# Starts admission on the cluster (infra/k8s/admission), from k8s-up.sh: Sigstore's
# policy-controller in cosign-system, its image promoted into the internal registry and
# signed like any other (scripts/lib/supply.sh), then the ClusterImagePolicies
# (image-policies.tmpl) with the devnet's public key in them, once the webhook answers.
# From then on a pod in a namespace labelled policy.sigstore.dev/include=true (every
# namespace of the devnet, infra/k8s/base) is admitted only if its image is signed by the
# devnet's key, with its SBOM and provenance if it was built here, with the attestation
# of its promotion if it was not; any other image is refused, and so is every pod while
# the webhook does not answer. scripts/k8s/k8s-check.sh shows it. Run again, it changes
# nothing that is in place.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k8s.sh
. scripts/lib/k8s.sh
# shellcheck source=scripts/lib/supply.sh
. scripts/lib/supply.sh
k8s_tools
ns=cosign-system
fail() { echo "k8s-admission: $*"; exit 1; }

# The CustomResourceDefinitions first, validated by the API server, and established
# before anything names them.
crds=infra/k8s/admission/crds.yaml
out="$(kc apply --dry-run=server -f "$crds" 2>&1)" || fail "the API server refuses $crds: $out"
kc apply -f "$crds" >/dev/null
kc wait --for=condition=Established --timeout=60s \
  crd/clusterimagepolicies.policy.sigstore.dev crd/trustroots.policy.sigstore.dev >/dev/null || fail "policy-controller's resource definitions are not established"
rendered="$(k8s_render infra/k8s/admission)" || fail "admission's manifests, for the internal registry, do not hold to the rules"
k8s_apply "$rendered"
if ! kc -n "$ns" rollout status deployment/policy-controller-webhook --timeout=300s >/dev/null; then
  kc -n "$ns" logs deployment/policy-controller-webhook --tail=30 || true
  fail "policy-controller is not ready"
fi
# The controller gives each of its four webhook configurations its rules and CA bundle
# once it runs, one after another; until then a webhook checks nothing, or its caller
# cannot trust it.
webhooks_set() {
  { kc get mutatingwebhookconfiguration defaulting.clusterimagepolicy.sigstore.dev policy.sigstore.dev -o json
    kc get validatingwebhookconfiguration validating.clusterimagepolicy.sigstore.dev policy.sigstore.dev -o json; } \
    | jq -s -r '[.[].items[].webhooks[] | ((.rules // []) | length > 0) and ((.clientConfig.caBundle // "") != "")] | (length == 4 and all)'
}
n=0
until [ "$(webhooks_set 2>/dev/null)" = true ]; do
  n=$((n + 2)); [ "$n" -lt 180 ] || fail "policy-controller has not set the rules and CA bundle of its four webhooks"
  sleep 2
done

# The policies, with the key's public half in place of @DEVNET_KEY@; checked by the
# webhook's own validation (a server dry run) before they are applied.
policies="$(while IFS= read -r line; do
  if [ "$line" = "@DEVNET_KEY@" ]; then sed 's/^/          /' "$supply_dir/cosign.pub"; else printf '%s\n' "$line"; fi
done <infra/k8s/admission/image-policies.tmpl)"
# The API server may still be reaching a webhook it was just given a CA bundle for: a
# call that does not get through is tried again for a minute. A refusal by the webhook
# fails at once.
n=0
until out="$(kc apply --dry-run=server -f - 2>&1 <<<"$policies")"; do
  case "$out" in *'failed calling webhook'*) ;; *) fail "the image policies are refused: $out" ;; esac
  n=$((n + 3)); [ "$n" -lt 60 ] || fail "the API server could not reach policy-controller's webhook for a minute: $(printf '%s' "$out" | tail -1)"
  sleep 3
done
kc apply -f - >/dev/null <<<"$policies"
# The controller compiles each policy into its ConfigMap, which the webhook reads.
n=0
until kc -n "$ns" get configmap config-image-policies -o json \
  | jq -e '(.data // {}) | has("signed") and has("built-here") and has("promoted")' >/dev/null; do
  n=$((n + 2)); [ "$n" -lt 120 ] || fail "policy-controller has not taken the image policies"
  sleep 2
done
echo "k8s-admission: ok, policy-controller $(kc -n "$ns" get deployment policy-controller-webhook -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/@sha256:\(.......\).*/@\1…/'); policies $(kc get clusterimagepolicies -o name | sed 's#.*/##' | tr '\n' ' ')"
