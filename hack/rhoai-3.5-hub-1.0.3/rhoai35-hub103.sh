#!/usr/bin/env bash
# TEST CLUSTERS ONLY. Runs Eval Hub 1.0.3 under the RHOAI 3.5.x operator, which ships Hub 1.0.0.
# Not supported: the product path is RHOAI 3.6 (see README.md next to this script).
#
#   ./rhoai35-hub103.sh override [--dry-run]   point RHOAI at the Hub 1.0.3 image
#   ./rhoai35-hub103.sh tenants  [--dry-run]   add what the 3.5 operator doesn't create to every
#                                              Hub tenant namespace (re-run after new users)
#   ./rhoai35-hub103.sh undo     [--dry-run]   remove both
#
# Environment:
#   HUB / HUB_NS   the EvalHub and its namespace (default: the cluster's only multi-tenant Hub)
#   HUB_IMAGE      the Hub 1.0.3 image (default: the one tested, by digest)
#
# Everything it creates carries the label amortized.ai/hack=rhoai35-hub103, and the
# Subscription carries the annotation amortized.ai/hack-rhoai35-hub103, so `undo` finds them.
set -euo pipefail

HUB_IMAGE="${HUB_IMAGE:-quay.io/evalhub/evalhub@sha256:bcd1ff16735208baa4db18325439c4ee3c05968e8d70b447f9d70a6838a19246}"
SUB_NS=redhat-ods-operator
SUB=rhods-operator
ENV_NAME=RELATED_IMAGE_ODH_EVAL_HUB_IMAGE
LABEL=amortized.ai/hack=rhoai35-hub103
ANNOTATION=amortized.ai/hack-rhoai35-hub103
TENANT_LABEL=evalhub.trustyai.opendatahub.io/tenant

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
CMD="${1:-}"; [ -n "$CMD" ] || usage
DRY=0
[ "${2:-}" = --dry-run ] && DRY=1

# run CMD... — prints it under --dry-run instead of running it.
run() {
  if [ "$DRY" = 1 ]; then printf '+ %s\n' "$*"; else "$@"; fi
}
# apply — `oc apply` a manifest from stdin, or print it under --dry-run.
apply() {
  if [ "$DRY" = 1 ]; then printf '+ oc apply -f - <<EOF\n'; cat; printf 'EOF\n'; else oc apply -f -; fi
}

require_rhoai35() {
  local v
  v="$(oc get dscinitialization -o jsonpath='{.items[0].status.release.version}' 2>/dev/null || true)"
  case "$v" in
    3.5.*) echo ">> RHOAI $v" ;;
    "") echo >&2 "can't read the RHOAI version (DSCInitialization); are you logged in as cluster admin?"; exit 1 ;;
    *) echo >&2 "refusing: this is for RHOAI 3.5.x only (found '${v:-unknown}'). RHOAI 3.6 ships Hub 1.0.3."; exit 1 ;;
  esac
}

find_hub() {
  if [ -n "${HUB_NS:-}" ]; then HUB="${HUB:-evalhub}"; return; fi
  local multi n
  multi="$(oc get evalhub -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name} {.spec.tenancy}{"\n"}{end}' \
    | awk 'NF >= 2 && ($3 == "" || $3 == "multi") { print $1 " " $2 }')"
  n="$(printf '%s\n' "$multi" | grep -c .)"
  if [ "$n" -ne 1 ]; then
    echo >&2 "found $n multi-tenant Hubs; set HUB_NS (and HUB)"; exit 1
  fi
  HUB_NS="${multi%% *}"; HUB="${multi##* }"
}

reconcile_hubs() {
  local ns name
  oc get evalhub -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' |
    while read -r ns name; do
      [ -n "$name" ] || continue
      run oc -n "$ns" annotate evalhub "$name" amortized.ai/reconcile="$(date +%s)" --overwrite
    done
}

# Index of our variable in the Subscription's spec.config.env, or empty.
env_index() {
  oc -n "$SUB_NS" get subscription "$SUB" -o jsonpath='{range .spec.config.env[*]}{.name}{"\n"}{end}' |
    awk -v want="$ENV_NAME" '$0 == want { print NR - 1; exit }'
}

override() {
  require_rhoai35
  local idx names hasconfig patch
  idx="$(env_index)"
  names="$(oc -n "$SUB_NS" get subscription "$SUB" -o jsonpath='{.spec.config.env[*].name}')"
  hasconfig="$(oc -n "$SUB_NS" get subscription "$SUB" -o jsonpath='{.spec.config}')"
  # spec.config.env is replaced as a whole by a merge patch, so add to it with a JSON patch and
  # keep whatever else is there.
  if [ -n "$idx" ]; then
    patch="[{\"op\":\"replace\",\"path\":\"/spec/config/env/$idx/value\",\"value\":\"$HUB_IMAGE\"}]"
  elif [ -n "$names" ]; then
    patch="[{\"op\":\"add\",\"path\":\"/spec/config/env/-\",\"value\":{\"name\":\"$ENV_NAME\",\"value\":\"$HUB_IMAGE\"}}]"
  elif [ -n "$hasconfig" ]; then
    patch="[{\"op\":\"add\",\"path\":\"/spec/config/env\",\"value\":[{\"name\":\"$ENV_NAME\",\"value\":\"$HUB_IMAGE\"}]}]"
  else
    patch="[{\"op\":\"add\",\"path\":\"/spec/config\",\"value\":{\"env\":[{\"name\":\"$ENV_NAME\",\"value\":\"$HUB_IMAGE\"}]}}]"
  fi
  run oc -n "$SUB_NS" patch subscription "$SUB" --type json -p "$patch"
  run oc -n "$SUB_NS" annotate subscription "$SUB" "$ANNOTATION=$(date -u +%Y-%m-%dT%H:%M:%SZ)" --overwrite
  # The operator applies the image when it next reconciles each Hub.
  reconcile_hubs
  echo ">> Hub image override set to $HUB_IMAGE. Check: oc get deploy -A -l app=eval-hub -o wide"
}

tenants() {
  require_rhoai35
  find_hub
  echo ">> Hub $HUB_NS/$HUB"
  local namespaces ns
  namespaces="$(oc get ns -l "$TENANT_LABEL" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')"
  if [ -z "$namespaces" ]; then echo ">> no tenant namespaces yet"; return; fi
  TMP_CA="$(mktemp)"
  trap 'rm -f "$TMP_CA"' EXIT
  for ns in $namespaces; do
    echo ">> $ns"
    # Hub 1.0.3 creates a NetworkPolicy per job and patches the job; the 3.5 operator grants
    # neither. OpenShift's owner-reference check also needs delete on the policy.
    apply <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: evalhub-1-0-3
  namespace: $ns
  labels: {amortized.ai/hack: rhoai35-hub103}
rules:
  - apiGroups: ["networking.k8s.io"]
    resources: ["networkpolicies"]
    verbs: ["get", "list", "create", "update", "delete"]
  - apiGroups: ["batch"]
    resources: ["jobs"]
    verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: evalhub-1-0-3
  namespace: $ns
  labels: {amortized.ai/hack: rhoai35-hub103}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: evalhub-1-0-3
subjects:
  - kind: ServiceAccount
    name: $HUB-service
    namespace: $HUB_NS
YAML
    # Hub 1.0.3's job sidecar reads MLflow's CA from <hub>-mlflow-ca-bundle; the 3.6 operator
    # creates it, 3.5 doesn't. RHOAI's MLflow cert is signed by the service CA.
    if oc -n "$ns" get configmap "$HUB-mlflow-ca-bundle" >/dev/null 2>&1; then
      echo "   $HUB-mlflow-ca-bundle exists"
    else
      oc -n "$ns" get configmap openshift-service-ca.crt -o jsonpath='{.data.service-ca\.crt}' >"$TMP_CA"
      run oc -n "$ns" create configmap "$HUB-mlflow-ca-bundle" --from-file=ca-bundle.crt="$TMP_CA"
      run oc -n "$ns" label configmap "$HUB-mlflow-ca-bundle" "$LABEL"
    fi
  done
}

undo() {
  local idx ours
  idx="$(env_index)"
  ours="$(oc -n "$SUB_NS" get subscription "$SUB" -o jsonpath="{.metadata.annotations.${ANNOTATION//./\\.}}")"
  if [ -n "$idx" ] && [ -z "$ours" ]; then
    # Someone set it by hand; leave it to them.
    echo ">> $ENV_NAME on the Subscription wasn't set by this script (no $ANNOTATION annotation); leaving it"
    echo "   to remove it: oc -n $SUB_NS patch subscription $SUB --type json -p '[{\"op\":\"remove\",\"path\":\"/spec/config/env/$idx\"}]'"
  elif [ -n "$idx" ]; then
    run oc -n "$SUB_NS" patch subscription "$SUB" --type json -p "[{\"op\":\"remove\",\"path\":\"/spec/config/env/$idx\"}]"
    run oc -n "$SUB_NS" annotate subscription "$SUB" "$ANNOTATION-"
    reconcile_hubs
  else
    echo ">> no $ENV_NAME override on the Subscription"
  fi
  run oc delete rolebindings,roles,configmaps -A -l "$LABEL" --ignore-not-found
}

case "$CMD" in
  override) override ;;
  tenants) tenants ;;
  undo) undo ;;
  *) usage ;;
esac
