#!/usr/bin/env bash
# Install the Amortized RHOAI tier. Cluster-admin required.
#
#   ./install.sh [gateway-namespace] [extra helm args for the umbrella...]
#
# Three releases:
#   1. openshell-platform  -> the OpenShell namespace (shared cluster infra: agent-sandbox
#      CRD + gateway + privileged SCC). The two `--set ...=null` flags clear the NVIDIA
#      subchart's securityContext so the restricted-v2 SCC injects a uid (Helm ignores
#      file-level nulls, so they must come from the CLI).
#   2. evalhub-platform    -> the Hub's namespace (a multi-tenant Eval Hub), or only network
#      access when an existing Hub is reused. Amortized's providers come from the amortized
#      chart, outside this release. See below.
#   3. amortized-rhoai     -> the gateway namespace (studio-gateway + nav registration +
#      the openshell-client-tls copy hook, pointed at the OpenShell namespace).
#
# Set OPENSHELL_NS to change the OpenShell namespace (default: openshell). Skip step 1
# by setting SKIP_OPENSHELL=1 if OpenShell is already installed.
#
# Eval Hub (step 2), EVALHUB=auto|on|off (default auto). It needs RHOAI 3.6+ (Hub 1.0.3+).
#   auto  install or reuse the Hub when the checks pass; otherwise print why and continue with
#         Hub off (evaluations run on Amortized's native engine).
#   on    the same, but a failed check or install aborts.
#   off   skip it.
# The cluster's only multi-tenant Hub is reused; with none, one is created in
# amortized-evalhub. EVALHUB_NAMESPACE / EVALHUB_NAME pick another. Amortized's providers
# (task, and benchmarks where the chart has them) are rendered from the amortized chart the
# gateway installs per user (studio-gateway.chart, from a -f release file or --set), applied
# as system ConfigMaps in RHOAI's applications namespace, and listed in the Hub's
# spec.providers; EVALHUB_CHART=<local chart dir> renders them from a checkout instead. The task
# adapter is ghcr.io/amortized-ai/evalhub-adapter:latest resolved to a digest, unless a -f
# release file pins evalhub.provider.adapterImage or EVALHUB_ADAPTER_IMAGE is set. A created Hub gets a
# bundled Postgres; EVALHUB_DB_SECRET names a Secret (key db-url) in the Hub namespace to use an
# existing database instead; a re-run keeps the database the Hub already uses. EVALHUB_WAIT
# (seconds, default 300) bounds the wait for the Hub to be Ready. Install never changes RHOAI's own Hub image.
#
# A read-only pre-flight gate (preflight.sh, same directory) runs FIRST and aborts if a
# required privilege/prerequisite is missing, so a bad env never half-applies. Bypass with
# SKIP_PREFLIGHT=1; point PREFLIGHT=/path/to/checker at a custom one.
#
# The enterprise MLflow tracking URI is auto-discovered from the operator MLflow Service
# (app=mlflow,component=mlflow). Override by passing --set studio-gateway.mlflow.trackingUri=...
set -euo pipefail
GATEWAY_NS="${1:-amortized-gateway}"
shift || true
OPENSHELL_NS="${OPENSHELL_NS:-openshell}"
EVALHUB="${EVALHUB:-auto}"
case "$EVALHUB" in auto|on|off) ;; *) echo >&2 "EVALHUB must be auto, on or off (got '$EVALHUB')"; exit 2;; esac
export EVALHUB
CHART_DIR="$(cd "$(dirname "$0")" && pwd)"
HELM_DIR="$(cd "$CHART_DIR/.." && pwd)"   # the helm/ dir holding the sibling charts

# A release file (-f) may pin the task adapter as evalhub.provider.adapterImage.
if [ -z "${EVALHUB_ADAPTER_IMAGE:-}" ]; then
  prev=""
  for a in "$@"; do
    f=""
    case "$prev" in -f|--values) f="$a";; esac
    case "$a" in --values=*) f="${a#--values=}";; esac
    if [ -n "$f" ] && [ -f "$f" ]; then
      pin="$(sed -n "s/^[[:space:]]*adapterImage:[[:space:]]*[\"']\{0,1\}\([^\"' #]*\).*/\1/p" "$f" | tail -1)"
      if [ -n "$pin" ]; then EVALHUB_ADAPTER_IMAGE="$pin"; fi
    fi
    prev="$a"
  done
fi
export EVALHUB_ADAPTER_IMAGE="${EVALHUB_ADAPTER_IMAGE:-}"

# The amortized chart the gateway will install per user, read from the umbrella rendered with
# this install's own arguments (so -f release files and --set count). Amortized's Eval Hub
# providers are rendered from the same chart. A rendering error here is the one step 3 would hit,
# so stop before any change.
helm dependency build "$CHART_DIR"
if [ "$EVALHUB" != off ] && [ -z "${EVALHUB_CHART:-}" ]; then
  if ! gw="$(helm template amortized-rhoai "$CHART_DIR" "$@" \
      --show-only charts/studio-gateway/templates/deployment.yaml 2>&1)"; then
    printf '%s\n' "$gw" >&2
    echo >&2 ">> can't render the amortized-rhoai chart with these arguments (output above)"
    exit 1
  fi
  gw_env() { printf '%s\n' "$gw" | awk -v n="$1" '$0 ~ "name: " n "$" { getline; sub(/.*value: */, ""); gsub(/"/, ""); print; exit }'; }
  EVALHUB_CHART="$(gw_env AMORTIZED_CHART_OCI)"
  EVALHUB_CHART_VERSION="$(gw_env AMORTIZED_CHART_VERSION)"
fi
export EVALHUB_CHART="${EVALHUB_CHART:-}" EVALHUB_CHART_VERSION="${EVALHUB_CHART_VERSION:-}"

# --- Pre-flight gate --------------------------------------------------------------
# Fail fast: run the read-only checker before any cluster change so we never half-apply a
# stack the caller lacks the privileges/prerequisites for. Bypass with SKIP_PREFLIGHT=1.
if [ "${SKIP_PREFLIGHT:-0}" != "1" ]; then
  PREFLIGHT="${PREFLIGHT:-$CHART_DIR/preflight.sh}"
  if [ -f "$PREFLIGHT" ]; then
    # Mirror any --set overrides the install will use into the checker so the gate tests
    # the same targets (plain env-var overrides are inherited by the subshell already).
    MLFLOW_OVERRIDE="${MLFLOW_TRACKING_URI:-}"; DASH_NS_OVERRIDE=""; DASH_DEP_OVERRIDE=""
    for a in "$@"; do
      case "$a" in
        *studio-gateway.mlflow.trackingUri=*)    MLFLOW_OVERRIDE="${a#*studio-gateway.mlflow.trackingUri=}";;
        *navRegistration.dashboard.namespace=*)  DASH_NS_OVERRIDE="${a#*navRegistration.dashboard.namespace=}";;
        *navRegistration.dashboard.deployment=*) DASH_DEP_OVERRIDE="${a#*navRegistration.dashboard.deployment=}";;
      esac
    done
    echo ">> [pre-flight] read-only prerequisite checks (SKIP_PREFLIGHT=1 to bypass)"
    if ! (
      export OPENSHELL_NS SKIP_OPENSHELL="${SKIP_OPENSHELL:-0}"
      if [ -n "$MLFLOW_OVERRIDE" ];   then export MLFLOW_TRACKING_URI="$MLFLOW_OVERRIDE"; fi
      if [ -n "$DASH_NS_OVERRIDE" ];  then export DASHBOARD_NS="$DASH_NS_OVERRIDE"; fi
      if [ -n "$DASH_DEP_OVERRIDE" ]; then export DASHBOARD_DEPLOY="$DASH_DEP_OVERRIDE"; fi
      bash "$PREFLIGHT" "$GATEWAY_NS"
    ); then
      echo >&2 ">> pre-flight FAILED — aborting before any changes. Fix the items above,"
      echo >&2 ">> or re-run with SKIP_PREFLIGHT=1 to bypass."
      exit 1
    fi
    echo
  else
    echo ">> [pre-flight] $PREFLIGHT not found — skipping gate (set SKIP_PREFLIGHT=1 to silence)" >&2
  fi
fi

if [ "${SKIP_OPENSHELL:-0}" != "1" ]; then
  echo ">> [1/3] OpenShell platform -> namespace '$OPENSHELL_NS'"
  helm dependency build "$HELM_DIR/openshell-platform"
  helm upgrade --install openshell-platform "$HELM_DIR/openshell-platform" \
    --namespace "$OPENSHELL_NS" --create-namespace \
    --set 'openshell.podSecurityContext.fsGroup=null' \
    --set 'openshell.securityContext.runAsUser=null'
else
  echo ">> [1/3] SKIP_OPENSHELL=1 — assuming OpenShell already installed in '$OPENSHELL_NS'"
fi

# Auto-discover the operator MLflow (enterprise mode) unless the caller passed it. The Hub
# saves evaluations to the same MLflow.
MLFLOW_ARGS=()
MLFLOW_URI=""
for a in "$@"; do
  case "$a" in *studio-gateway.mlflow.trackingUri=*) MLFLOW_URI="${a#*studio-gateway.mlflow.trackingUri=}";; esac
done
if [ -z "$MLFLOW_URI" ]; then
  read -r MNS MNAME MPORT <<< "$(oc get svc -A -l app=mlflow,component=mlflow \
    -o jsonpath='{.items[0].metadata.namespace} {.items[0].metadata.name} {.items[0].spec.ports[0].port}' 2>/dev/null || true)"
  if [ -n "${MNAME:-}" ]; then
    MLFLOW="https://$MNAME.$MNS.svc:$MPORT"
    MLFLOW_URI="$MLFLOW/mlflow"
    echo ">> discovered operator MLflow: $MLFLOW"
    MLFLOW_ARGS=(--set "studio-gateway.mlflow.trackingUri=$MLFLOW_URI" \
                 --set "studio-gateway.mlflow.upstream=$MLFLOW")
  else
    echo ">> WARNING: no operator MLflow Service (app=mlflow,component=mlflow) found — enterprise"
    echo ">>          mode needs it. Pass --set studio-gateway.mlflow.trackingUri=... or run where"
    echo ">>          RHOAI MLflow lives."
  fi
fi

# --- Eval Hub ---------------------------------------------------------------------
# The gateway gets the Hub's settings only when this step succeeds; otherwise its url is
# cleared, so new users get the native engine.
HUB_ARGS=(--set "studio-gateway.evalhub.url=")
hub_off() {
  if [ "$EVALHUB" = on ]; then
    echo >&2 ">> Eval Hub FAILED (EVALHUB=on): $1"
    exit 1
  fi
  echo ">> Eval Hub OFF: $1"
  echo ">>   New users' evaluations use the native engine. EVALHUB=on makes this an error."
}
# uninstall.sh deletes the provider ConfigMaps named in amortized.ai/providers
# (<namespace>:<name>,...): they carry no label of Amortized's own. Recorded as soon as the
# Hub exists, so a later failed step doesn't hide them; a union, so a re-run with a chart that
# has fewer providers keeps the earlier ones listed.
eh_record_providers() {
  local prev cms="$EH_PROVIDER_CMS"
  prev="$(oc get evalhub "$EH_NAME" -n "$EH_NS" -o jsonpath='{.metadata.annotations.amortized\.ai/providers}')" || return 1
  if [ -n "$prev" ] && [ "${prev%%:*}" = "$EH_APPNS" ]; then cms="${prev#*:} $cms"; fi
  cms="$(printf '%s' "$cms" | tr -s ', ' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -)"
  oc annotate evalhub "$EH_NAME" -n "$EH_NS" --overwrite "amortized.ai/providers=$EH_APPNS:$cms"
}
# The operator copies a system provider into a Hub only when spec.providers lists it.
# amortized.ai/added-providers tells uninstall.sh which entries install added;
# amortized.ai/providers-hash changes with the providers' content, so the operator copies it
# in again.
eh_add_providers() {
  local providers id op added want missing
  added="$(oc get evalhub "$EH_NAME" -n "$EH_NS" -o jsonpath='{.metadata.annotations.amortized\.ai/added-providers},{.metadata.annotations.amortized\.ai/added-provider}')" || return 1
  for id in $EH_PROVIDER_IDS; do
    providers="$(oc get evalhub "$EH_NAME" -n "$EH_NS" -o jsonpath='{.spec.providers[*]}')" || return 1
    case " $providers " in
      *" $id "*) ;;
      *)
        if [ -n "$providers" ]; then
          op="{\"op\":\"add\",\"path\":\"/spec/providers/-\",\"value\":\"$id\"}"
        else
          op="{\"op\":\"add\",\"path\":\"/spec/providers\",\"value\":[\"$id\"]}"
        fi
        oc patch evalhub "$EH_NAME" -n "$EH_NS" --type json -p "[$op]" || return 1
        added="$added,$id"
        ;;
    esac
  done
  # amortized.ai/added-provider and provider-image: the single-provider annotations of earlier installs.
  added="$(printf '%s' "$added" | tr ',' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -)"
  oc annotate evalhub "$EH_NAME" -n "$EH_NS" --overwrite \
    "amortized.ai/added-providers=$added" \
    "amortized.ai/providers-hash=$(printf '%s' "$EH_PROVIDERS_YAML" | cksum | awk '{ print $1 }')" \
    amortized.ai/added-provider- amortized.ai/provider-image- || return 1
  for _ in $(seq 1 60); do
    want="$(oc get deploy "$EH_NAME" -n "$EH_NS" -o jsonpath='{.spec.template.spec.volumes[*].projected.sources[*].configMap.name}' 2>/dev/null)"
    missing=""
    for id in $EH_PROVIDER_IDS; do
      case " $want " in *" $EH_NAME-provider-$id "*) ;; *) missing="$missing $EH_NAME-provider-$id";; esac
    done
    if [ -z "$missing" ]; then
      oc rollout status "deploy/$EH_NAME" -n "$EH_NS" --timeout="${EVALHUB_WAIT:-300}s"
      return
    fi
    sleep 5
  done
  echo >&2 ">> the operator didn't mount$missing in the Hub within 5 minutes"
  return 1
}
if [ "$EVALHUB" = off ]; then
  echo ">> [2/3] EVALHUB=off — skipping Eval Hub; evaluations use the native engine"
else
  echo ">> [2/3] Eval Hub (EVALHUB=$EVALHUB)"
  # shellcheck source=evalhub-lib.sh
  . "$CHART_DIR/evalhub-lib.sh"
  EH_MLFLOW="$MLFLOW_URI"
  evalhub_check
  if [ -n "$EH_INFO" ]; then printf '%s\n' "$EH_INFO" | sed 's/^/   /'; fi
  if [ -n "$EH_WARNINGS" ]; then printf '%s\n' "$EH_WARNINGS" | sed 's/^/   WARNING: /'; fi
  if [ "$EH_OK" != 1 ]; then
    hub_off "$EH_WHY"
  else
    hub_ready=1
    if [ "$EH_MODE" = create ] && ! oc get ns "$EH_NS" >/dev/null 2>&1; then
      # uninstall.sh deletes the namespace only when it carries this label.
      oc create namespace "$EH_NS"
      oc label namespace "$EH_NS" amortized.ai/created-by=amortized-deploy
    fi
    # On RHOAI 3.5 the operator puts no NetworkPolicy on the Hub, and the chart's would then
    # be the only one, blocking everything else.
    server_access=true
    if [ "$EH_RHOAI35" = 1 ]; then server_access=false; fi
    DB_ARGS=()
    if [ -n "$EH_DB_SECRET" ]; then
      DB_ARGS=(--set evalhub.database.bundled=false --set "evalhub.database.existingSecret=$EH_DB_SECRET")
    fi
    # The providers go in before the release: the operator fails to reconcile a Hub whose
    # spec.providers lists an ID with no ConfigMap, and upgrading an earlier install removes
    # that install's provider ConfigMap. Server-side apply: a client-side apply would copy each
    # ConfigMap into an annotation, and the lm-eval catalog alone is over 100 KB (the limit for
    # all annotations is 256 KiB).
    echo ">> Amortized's providers ($EH_PROVIDER_IDS) -> $EH_APPNS"
    if ! printf '%s\n' "$EH_PROVIDERS_YAML" |
        oc apply --server-side --force-conflicts --field-manager=amortized-deploy -f -; then
      hub_ready=0
      hub_off "couldn't apply Amortized's provider ConfigMaps in $EH_APPNS (output above)"
    elif ! helm upgrade --install evalhub-platform "$HELM_DIR/evalhub-platform" \
        --namespace "$EH_NS" \
        --set "evalhub.create=$([ "$EH_MODE" = create ] && echo true || echo false)" \
        --set "evalhub.name=$EH_NAME" \
        --set "evalhub.mlflowTrackingUri=$MLFLOW_URI" \
        --set "evalhub.serverAccess.enabled=$server_access" \
        ${DB_ARGS[@]+"${DB_ARGS[@]}"}; then
      hub_ready=0
      hub_off "helm install of evalhub-platform in $EH_NS failed (output above)"
    elif ! eh_record_providers; then
      hub_ready=0
      hub_off "couldn't record Amortized's providers on Hub $EH_NS/$EH_NAME (output above)"
    elif ! oc wait "evalhub/$EH_NAME" -n "$EH_NS" --for=condition=Ready --timeout="${EVALHUB_WAIT:-300}s"; then
      hub_ready=0
      hub_off "Hub $EH_NS/$EH_NAME isn't Ready after ${EVALHUB_WAIT:-300}s: $(eh_hub_not_ready "$EH_NAME" "$EH_NS") (left installed: oc get evalhub -n $EH_NS)"
    fi
    if [ "$hub_ready" = 1 ] && ! eh_add_providers; then
      hub_ready=0
      hub_off "couldn't list Amortized's providers on Hub $EH_NS/$EH_NAME (output above)"
    fi
    if [ "$hub_ready" = 1 ]; then
      echo ">> Eval Hub ON: $EH_URL"
      HUB_ARGS=(--set "studio-gateway.evalhub.url=$EH_URL" \
                --set "studio-gateway.evalhub.name=$EH_NAME" \
                --set "studio-gateway.evalhub.namespace=$EH_NS")
      if [ "$EH_RHOAI35" = 1 ]; then
        echo ">>   RHOAI 3.5 (test only): after each new user is provisioned, run"
        echo ">>   hack/rhoai-3.5-hub-1.0.3/rhoai35-hub103.sh tenants"
      fi
    fi
  fi
fi

echo ">> [3/3] Amortized RHOAI tier -> namespace '$GATEWAY_NS'"

helm upgrade --install amortized-rhoai "$CHART_DIR" \
  --namespace "$GATEWAY_NS" --create-namespace \
  --set openshellClientTls.sourceNamespace="$OPENSHELL_NS" \
  ${MLFLOW_ARGS[@]+"${MLFLOW_ARGS[@]}"} \
  "${HUB_ARGS[@]}" \
  "$@"

echo
echo "Installed. The Studio nav item appears once the RHOAI dashboard finishes rolling out"
echo "the updated MODULE_FEDERATION_CONFIG (~2-5 min); refresh the dashboard to see it. Watch:"
echo "  oc rollout status deploy/rhods-dashboard -n redhat-ods-applications"
echo
echo "The embedded-nav registration sets the dashboard operator to Ready=False while the"
echo "plugin is registered (expected; restored on 'helm uninstall amortized-rhoai')."
