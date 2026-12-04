# Eval Hub checks shared by preflight.sh and install.sh. READ-ONLY: `oc get`, `oc auth can-i`,
# `oc image info` and `helm template` (renders locally) only. Source this file, then call
# evalhub_check.
#
# Inputs (environment):
#   EVALHUB_NAMESPACE / EVALHUB_NAME   pick the Hub to reuse, or where to create one
#                                      (defaults: reuse the cluster's only multi-tenant Hub,
#                                      else create evalhub in amortized-evalhub)
#   EVALHUB_ADAPTER_IMAGE              the task adapter (default: :latest, resolved to a digest)
#   EVALHUB_CHART                      the amortized chart Amortized's providers are rendered
#                                      from: an OCI reference or a local chart directory
#                                      (default: the published chart; install.sh passes the one
#                                      the gateway installs per user)
#   EVALHUB_CHART_VERSION              its version (empty: the newest published, as the gateway
#                                      does; ignored for a local directory)
#   EVALHUB_DB_SECRET                  when creating a Hub: use an existing database instead of
#                                      a bundled Postgres; a Secret in the Hub namespace with
#                                      the key db-url. Unset on a re-run: the Hub keeps the
#                                      database it already uses
#   EVALHUB_ALLOW_RHOAI35=1            accept RHOAI 3.5.x once a Hub 1.0.3 image override is in
#                                      place (test clusters only; hack/rhoai-3.5-hub-1.0.3)
#   EH_MLFLOW                          the MLflow tracking URI install.sh will use
#
# Results:
#   EH_OK=1|0       0 = the Hub can't be used; EH_WHY says why
#   EH_WARNINGS     advisories, one per line
#   EH_INFO         what was found, one per line
#   EH_MODE         create | reuse
#   EH_NS EH_NAME EH_URL EH_ADAPTER
#   EH_APPNS        RHOAI's applications namespace, where the provider ConfigMaps go
#   EH_PROVIDERS_YAML   Amortized's provider ConfigMaps, rendered (all in EH_APPNS)
#   EH_PROVIDER_IDS     their provider IDs, space-separated
#   EH_PROVIDER_CMS     their ConfigMap names, space-separated
#   EH_DB_SECRET    the existing-database Secret (create only), or empty for bundled Postgres
#   EH_RHOAI EH_HUB EH_RHOAI35      versions found; EH_RHOAI35=1 when running on 3.5.x

# shellcheck disable=SC2034  # the EH_* results are read by the scripts that source this
EH_MIN_RHOAI=3.6
EH_TESTED_RHOAI=3.6
EH_MIN_HUB=1.0.3
EH_TESTED_HUB=1.0.3
EH_ADAPTER_REPO=ghcr.io/amortized-ai/evalhub-adapter
EH_CHART_OCI=oci://ghcr.io/amortized-ai/charts/amortized

# eh_ver_cmp A B -> prints -1, 0 or 1 (numeric, dot-separated; a leading "v" is ignored).
eh_ver_cmp() {
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
    na = split(a, x, "."); nb = split(b, y, "."); n = (na > nb) ? na : nb
    for (i = 1; i <= n; i++) {
      p = x[i] + 0; q = y[i] + 0
      if (p < q) { print -1; exit } if (p > q) { print 1; exit }
    }
    print 0 }'
}
# eh_minor 3.6.2 -> 3.6
eh_minor() { printf '%s' "${1#v}" | awk -F. '{ print $1 "." $2 }'; }
# eh_image_info IMAGE — `oc image info` text output for linux/amd64 (it has no jsonpath output).
eh_image_info() { oc image info "$1" --filter-by-os linux/amd64 2>/dev/null || true; }

# eh_hub_is_ours NS NAME — the Hub came from the evalhub-platform release. install.sh keeps
# managing it as created: reusing it would render the release without the Hub and its
# database, and Helm would delete them.
eh_hub_is_ours() {
  [ "$(oc get evalhub "$2" -n "$1" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null)" = evalhub-platform ]
}

# eh_hub_not_ready NAME NS — the Hub's Ready message, or a stand-in when it has none yet.
eh_hub_not_ready() {
  local msg
  msg="$(oc get evalhub "$1" -n "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null || true)"
  printf '%s' "${msg:-no Ready condition yet}"
}
eh_fail() { EH_OK=0; EH_WHY="$1"; }
eh_warn() { EH_WARNINGS="${EH_WARNINGS:+$EH_WARNINGS
}$1"; }
eh_info() { EH_INFO="${EH_INFO:+$EH_INFO
}$1"; }

evalhub_check() {
  EH_OK=1; EH_WHY=""; EH_WARNINGS=""; EH_INFO=""; EH_MODE=""; EH_NS=""; EH_NAME=""
  EH_URL=""; EH_ADAPTER=""; EH_DB_SECRET=""; EH_RHOAI=""; EH_HUB=""; EH_RHOAI35=0; EH_APPNS=""
  EH_PROVIDERS_YAML=""; EH_PROVIDER_IDS=""; EH_PROVIDER_CMS=""

  # 1. The operator: the EvalHub CRD comes with RHOAI's TrustyAI component.
  if ! oc get crd evalhubs.trustyai.opendatahub.io >/dev/null 2>&1; then
    eh_fail "no EvalHub CRD: turn on RHOAI's TrustyAI component (DataScienceCluster spec.components.trustyai.managementState: Managed)"
    return
  fi

  # 2. RHOAI version: 3.6 ships Hub 1.0.3 and an operator that sets up tenant namespaces.
  EH_RHOAI="$(oc get dscinitialization -o jsonpath='{.items[0].status.release.version}' 2>/dev/null || true)"
  local appns
  appns="$(oc get dscinitialization -o jsonpath='{.items[0].spec.applicationsNamespace}' 2>/dev/null || true)"
  appns="${appns:-redhat-ods-applications}"
  EH_APPNS="$appns"
  if [ -z "$EH_RHOAI" ]; then
    eh_fail "can't read the RHOAI version (DSCInitialization status.release.version)"
    return
  fi
  eh_info "RHOAI $EH_RHOAI"
  if [ "$(eh_ver_cmp "$(eh_minor "$EH_RHOAI")" "$EH_MIN_RHOAI")" -lt 0 ]; then
    if [ "$(eh_minor "$EH_RHOAI")" = 3.5 ] && [ "${EVALHUB_ALLOW_RHOAI35:-0}" = 1 ]; then
      EH_RHOAI35=1
      eh_warn "RHOAI $EH_RHOAI accepted (EVALHUB_ALLOW_RHOAI35=1): test clusters only, and each user namespace needs hack/rhoai-3.5-hub-1.0.3 'tenants'"
    else
      eh_fail "RHOAI $EH_RHOAI: Eval Hub needs RHOAI $EH_MIN_RHOAI or newer (its operator sets up tenant namespaces and ships Hub $EH_MIN_HUB)"
      return
    fi
  elif [ "$(eh_ver_cmp "$(eh_minor "$EH_RHOAI")" "$EH_TESTED_RHOAI")" -gt 0 ]; then
    eh_warn "RHOAI $EH_RHOAI is newer than tested ($EH_TESTED_RHOAI)"
  fi

  # 3. Which Hub: reuse a multi-tenant one, or create one. Two multi-tenant Hubs would both
  #    serve every tenant-labelled namespace.
  local hubs multi n
  hubs="$(oc get evalhub -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name} {.spec.tenancy}{"\n"}{end}' 2>/dev/null || true)"
  multi="$(printf '%s\n' "$hubs" | awk 'NF >= 2 && ($3 == "" || $3 == "multi") { print $1 " " $2 }')"
  n="$(printf '%s\n' "$multi" | awk 'NF { c++ } END { print c + 0 }')"
  if [ -n "${EVALHUB_NAMESPACE:-}" ]; then
    EH_NS="$EVALHUB_NAMESPACE"
    local here
    here="$(printf '%s\n' "$multi" | awk -v ns="$EH_NS" -v want="${EVALHUB_NAME:-}" \
      '$1 == ns && (want == "" || $2 == want) { print $2; exit }')"
    if [ -n "$here" ]; then
      EH_MODE=reuse; EH_NAME="$here"
      if eh_hub_is_ours "$EH_NS" "$EH_NAME"; then EH_MODE=create; fi
    elif [ "$n" -gt 0 ]; then
      eh_fail "a multi-tenant Hub already runs at $(printf '%s' "$multi" | awk 'NR == 1' | tr ' ' /); reuse it (unset EVALHUB_NAMESPACE) instead of creating a second in $EH_NS"
      return
    else
      EH_MODE=create; EH_NAME="${EVALHUB_NAME:-evalhub}"
    fi
  elif [ "$n" -eq 0 ]; then
    EH_MODE=create; EH_NS=amortized-evalhub; EH_NAME="${EVALHUB_NAME:-evalhub}"
  elif [ "$n" -eq 1 ]; then
    EH_MODE=reuse; EH_NS="${multi%% *}"; EH_NAME="${multi##* }"
    if eh_hub_is_ours "$EH_NS" "$EH_NAME"; then EH_MODE=create; fi
  else
    eh_fail "$n multi-tenant Hubs found; pick one with EVALHUB_NAMESPACE (and EVALHUB_NAME): $(printf '%s' "$multi" | tr ' ' / | tr '\n' ' ')"
    return
  fi
  EH_URL="https://$EH_NAME.$EH_NS.svc:8443"
  eh_info "Hub: $EH_MODE $EH_NS/$EH_NAME"

  # studio-gateway names the operator's job ServiceAccount <hub>-<hub namespace>-job; the
  # operator shortens names past 63 characters, and the gateway doesn't.
  if [ "$(printf '%s-%s-job' "$EH_NAME" "$EH_NS" | wc -c)" -gt 63 ]; then
    eh_fail "'$EH_NAME-$EH_NS-job' is longer than 63 characters; use a shorter Hub name or namespace"
    return
  fi
  if [ "$EH_MODE" = create ]; then
    local nslabels
    nslabels="$(oc get ns "$EH_NS" -o jsonpath='{.metadata.labels}' 2>/dev/null || true)"
    if case "$nslabels" in *evalhub.trustyai.opendatahub.io/tenant*) true;; *) false;; esac; then
      eh_fail "namespace $EH_NS is a Hub tenant; a multi-tenant Hub can't run there (InvalidPlacement)"
      return
    fi
    case "$EH_NS" in amz-*) eh_fail "namespace $EH_NS is a user namespace; put the Hub in its own"; return;; esac
    # On a re-run, keep the database the Hub already uses. Helm drops the previous run's
    # values, so without this a Hub first installed with EVALHUB_DB_SECRET would move to a new,
    # empty bundled Postgres.
    local db="${EVALHUB_DB_SECRET:-}" cur
    cur="$(oc get evalhub "$EH_NAME" -n "$EH_NS" -o jsonpath='{.spec.database.secret}' 2>/dev/null || true)"
    if [ "$cur" = evalhub-db ] && [ -n "$db" ]; then
      eh_warn "EVALHUB_DB_SECRET=$db moves the Hub off its bundled Postgres; Helm then deletes that Postgres and its volume"
    elif [ -n "$cur" ] && [ -z "$db" ]; then
      db="$cur"
    elif [ -n "$cur" ] && [ "$db" != "$cur" ]; then
      eh_warn "EVALHUB_DB_SECRET=$db moves the Hub from the database in Secret $cur to another one"
    fi
    if [ -n "$db" ] && [ "$db" != evalhub-db ]; then
      # Checks the key is there without printing it.
      local has
      has="$(oc get secret "$db" -n "$EH_NS" -o go-template='{{with .data}}{{if index . "db-url"}}yes{{end}}{{end}}' 2>/dev/null || true)"
      if [ "$has" != yes ]; then
        eh_fail "database: no Secret $db with key db-url in $EH_NS (create the namespace and the Secret first)"
        return
      fi
      EH_DB_SECRET="$db"
      eh_info "database: existing, Secret $EH_DB_SECRET"
    else
      eh_info "database: bundled Postgres"
    fi
  else
    local ready
    ready="$(oc get evalhub "$EH_NAME" -n "$EH_NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    if [ "$ready" != True ]; then
      eh_fail "Hub $EH_NS/$EH_NAME isn't Ready: $(eh_hub_not_ready "$EH_NAME" "$EH_NS")"
      return
    fi
    if [ -n "${EVALHUB_DB_SECRET:-}" ]; then eh_warn "EVALHUB_DB_SECRET is ignored: the reused Hub keeps its own database"; fi
  fi

  # 4. Hub version, from the image the Hub runs (reuse) or the operator will use (create).
  local img=""
  if [ "$EH_MODE" = reuse ]; then
    img="$(oc get deploy -n "$EH_NS" -l "app=eval-hub,component=api,instance=$EH_NAME" \
      -o jsonpath='{.items[0].spec.template.spec.containers[0].image}' 2>/dev/null || true)"
  fi
  if [ -z "$img" ]; then
    img="$(oc get deploy -n "$appns" -l control-plane=trustyai-service-operator \
      -o jsonpath='{.items[0].spec.template.spec.containers[*].env[?(@.name=="RELATED_IMAGE_ODH_EVAL_HUB_IMAGE")].value}' 2>/dev/null || true)"
  fi
  if [ -z "$img" ]; then
    img="$(oc get configmap trustyai-service-operator-config -n "$appns" -o jsonpath='{.data.evalHubImage}' 2>/dev/null || true)"
  fi
  if [ -n "$img" ]; then
    EH_HUB="$(eh_image_info "$img" |
      sed -n 's/.*[[:space:]]org\.opencontainers\.image\.version=\([^[:space:]]*\).*/\1/p' | awk 'NR == 1')"
    EH_HUB="${EH_HUB#v}"
  fi
  if [ -n "$EH_HUB" ]; then
    eh_info "Hub $EH_HUB ($img)"
  elif [ "$EH_RHOAI35" = 1 ]; then
    eh_fail "can't confirm Hub $EH_MIN_HUB on RHOAI $EH_RHOAI (image ${img:-not found}); apply hack/rhoai-3.5-hub-1.0.3 'override' first"
    return
  else
    # RHOAI's own images carry RHOAI's version, not the Hub's. Each release ships one Hub.
    case "$(eh_minor "$EH_RHOAI")" in
      3.6) EH_HUB=1.0.3 ;;
      3.7) EH_HUB=1.1.0 ;;
    esac
    if [ -n "$EH_HUB" ]; then
      eh_info "Hub $EH_HUB (the version RHOAI $(eh_minor "$EH_RHOAI") ships; image ${img:-not found})"
    else
      eh_warn "can't read the Hub version (image ${img:-not found}); RHOAI $EH_RHOAI is newer than tested"
    fi
  fi
  if [ -n "$EH_HUB" ]; then
    if [ "$(eh_ver_cmp "$EH_HUB" "$EH_MIN_HUB")" -lt 0 ]; then
      eh_fail "Hub $EH_HUB: Amortized needs Hub $EH_MIN_HUB or newer"
      return
    elif [ "$(eh_ver_cmp "$EH_HUB" "$EH_TESTED_HUB")" -gt 0 ]; then
      eh_warn "Hub $EH_HUB is newer than tested ($EH_TESTED_HUB)"
    fi
  fi

  # 5. MLflow: the Hub saves evaluations to RHOAI's operator MLflow.
  if [ -z "${EH_MLFLOW:-}" ]; then
    eh_fail "no RHOAI MLflow found; the Hub saves evaluations there"
    return
  fi

  # 6. The task adapter, pinned by digest.
  EH_ADAPTER="${EVALHUB_ADAPTER_IMAGE:-${EH_ADAPTER_REPO}:latest}"
  case "$EH_ADAPTER" in
    *@sha256:*) ;;
    *)
      # The tag's own digest: the manifest list when there is one, else the image.
      local info digest
      info="$(eh_image_info "$EH_ADAPTER")"
      digest="$(printf '%s\n' "$info" | sed -n 's/^Manifest List:[[:space:]]*//p' | awk 'NR == 1')"
      [ -n "$digest" ] || digest="$(printf '%s\n' "$info" | sed -n 's/^Digest:[[:space:]]*//p' | awk 'NR == 1')"
      if [ -z "$digest" ]; then
        eh_fail "can't resolve the task adapter $EH_ADAPTER to a digest (not published, or no registry access from here); set EVALHUB_ADAPTER_IMAGE=<repo>@sha256:<digest>"
        return
      fi
      EH_ADAPTER="${EH_ADAPTER%:*}@$digest"
      ;;
  esac
  eh_info "task adapter $EH_ADAPTER"

  # 7. Amortized's providers, rendered from the amortized chart the gateway installs per user,
  #    so the Hub runs the adapter images that chart's benchmark contract describes.
  local chart="${EVALHUB_CHART:-$EH_CHART_OCI}" ver="${EVALHUB_CHART_VERSION:-}" err
  local -a verarg=()
  if [ -d "$chart" ]; then ver=""; elif [ -n "$ver" ]; then verarg=(--version "$ver"); fi
  err="$(mktemp)"
  if ! EH_PROVIDERS_YAML="$(helm template amortized-providers "$chart" ${verarg[@]+"${verarg[@]}"} \
      --show-only templates/evalhub.yaml \
      --set evalhub.operator.createProviders=true \
      --set-string "evalhub.operator.namespaceForProviders=$EH_APPNS" \
      --set-string "evalhub.operator.taskAdapterImage=$EH_ADAPTER" 2>"$err")"; then
    if grep -q 'could not find template templates/evalhub.yaml' "$err"; then
      eh_fail "the amortized chart $chart${ver:+ $ver} has no Eval Hub providers (it predates Eval Hub)"
    else
      eh_fail "can't render Amortized's providers from $chart${ver:+ $ver}: $(grep -m1 '^Error' "$err" || tail -1 "$err")"
    fi
    rm -f "$err"
    return
  fi
  rm -f "$err"
  # Rendering an OCI chart prints "Pulled: …" and "Digest: …" on stdout before the YAML.
  EH_PROVIDERS_YAML="$(printf '%s\n' "$EH_PROVIDERS_YAML" | sed -n '/^---/,$p')"
  # Install applies this as is in RHOAI's applications namespace, so it must hold provider
  # ConfigMaps there and nothing else.
  local kinds nss
  kinds="$(printf '%s\n' "$EH_PROVIDERS_YAML" | sed -n 's/^kind:[[:space:]]*//p' | sort -u | tr '\n' ' ')"
  nss="$(printf '%s\n' "$EH_PROVIDERS_YAML" | sed -n 's/^  namespace:[[:space:]]*//p' | sort -u | tr '\n' ' ')"
  EH_PROVIDER_IDS="$(printf '%s\n' "$EH_PROVIDERS_YAML" |
    sed -n 's/^    trustyai\.opendatahub\.io\/evalhub-provider-name:[[:space:]]*//p' | tr -d '"' | tr '\n' ' ')"
  EH_PROVIDER_IDS="${EH_PROVIDER_IDS% }"
  EH_PROVIDER_CMS="$(printf '%s\n' "$EH_PROVIDERS_YAML" | sed -n 's/^  name:[[:space:]]*//p' | tr '\n' ' ')"
  EH_PROVIDER_CMS="${EH_PROVIDER_CMS% }"
  if [ -z "$EH_PROVIDER_IDS" ]; then
    eh_fail "the amortized chart $chart${ver:+ $ver} rendered no Eval Hub providers"
    return
  fi
  if [ "$kinds" != "ConfigMap " ] || [ "$nss" != "$EH_APPNS " ] ||
     [ "$(printf '%s' "$EH_PROVIDER_IDS" | wc -w)" -ne "$(printf '%s' "$EH_PROVIDER_CMS" | wc -w)" ]; then
    eh_fail "the amortized chart $chart${ver:+ $ver} rendered more than provider ConfigMaps in $EH_APPNS (kinds: ${kinds% }; namespaces: ${nss% })"
    return
  fi
  eh_info "providers $EH_PROVIDER_IDS, from $chart${ver:+ $ver}"

  # 8. Privileges: the chart's objects, the provider ConfigMaps, the Hub's spec.providers.
  local r
  for r in configmaps networkpolicies.networking.k8s.io; do
    oc auth can-i create "$r" -n "$EH_NS" >/dev/null 2>&1 || { eh_fail "can't create $r in $EH_NS"; return; }
  done
  # Server-side apply needs patch, and create for a ConfigMap that isn't there yet.
  for r in create patch; do
    oc auth can-i "$r" configmaps -n "$EH_APPNS" >/dev/null 2>&1 || { eh_fail "can't $r configmaps in $EH_APPNS (Amortized's providers)"; return; }
  done
  oc auth can-i patch evalhubs.trustyai.opendatahub.io -n "$EH_NS" >/dev/null 2>&1 || { eh_fail "can't patch evalhubs in $EH_NS (the Hub's spec.providers)"; return; }
  if [ "$EH_MODE" = create ]; then
    local need=evalhubs.trustyai.opendatahub.io
    if [ -z "$EH_DB_SECRET" ]; then need="$need secrets persistentvolumeclaims services deployments.apps"; fi
    for r in $need; do
      oc auth can-i create "$r" -n "$EH_NS" >/dev/null 2>&1 || { eh_fail "can't create $r in $EH_NS"; return; }
    done
  fi
}
