#!/usr/bin/env bash
# Tear down the Amortized RHOAI tier installed by install.sh. Cluster-admin required.
#
#   ./uninstall.sh [gateway-namespace]
#
# Removes ONLY what install.sh creates:
#   1. the amortized-rhoai umbrella release (its pre-delete hooks de-register the dashboard
#      nav — reverting to the federation-config ConfigMap baseline, operator back to Ready —
#      and delete the copied openshell-client-tls Secret);
#   2. the spec.providers entries install added to the Hub; the evalhub-platform release (the
#      Hub and its database when install created them, or only network policy on a reused Hub)
#      and the Hub namespace when install created it (label amortized.ai/created-by=amortized-deploy);
#      then Amortized's provider ConfigMaps in RHOAI's applications namespace (the same label);
#   3. the openshell-platform release + the sandboxes CRD + ns openshell/agent-sandbox-system
#      (via that chart's uninstall.sh, since plain `helm uninstall` leaves the CRD + ns);
#   4. the gateway namespace + every per-user amz-<user>-<hash> namespace (each holds a core
#      `amortized` release);
#   5. orphaned studio-gateway ClusterRoleBindings whose subject namespace no longer exists.
#
# Knobs: OPENSHELL_NS (default: openshell); SKIP_OPENSHELL=1 leaves the shared OpenShell
# platform in place.
#
# PRESERVES (never touched): the operator/enterprise MLflow, ns amortized / amortized-jobs,
# other users' amortized-u-* / *-amortized backends, all redhat-ods-* resources, and a Hub
# that install reused.
set -uo pipefail   # deliberately NOT -e: best-effort teardown — keep going, then summarize.

GATEWAY_NS="${1:-amortized-gateway}"
OPENSHELL_NS="${OPENSHELL_NS:-openshell}"
CHART_DIR="$(cd "$(dirname "$0")" && pwd)"
HELM_DIR="$(cd "$CHART_DIR/.." && pwd)"   # the helm/ dir holding the sibling charts

echo ">> [1/5] uninstall the amortized-rhoai umbrella (ns '$GATEWAY_NS')"
helm uninstall amortized-rhoai -n "$GATEWAY_NS" 2>/dev/null || echo "   (release not found — skipping)"

echo ">> [2/5] Amortized's providers, then evalhub-platform (the Hub install created, or network access on a reused one)"
hub_ns="$(helm list -A --filter '^evalhub-platform$' --no-headers 2>/dev/null | awk 'NR == 1 { print $2 }')"
if [ -n "$hub_ns" ]; then
  # install.sh listed Amortized's providers on the Hub; take them out first, or the operator
  # can't reconcile the Hub once their ConfigMaps are gone. (amortized.ai/added-provider and
  # provider-image: the single-provider annotations of earlier installs, whose ConfigMap the
  # release itself removes; amortized.ai/providers: earlier installs' ConfigMap list.)
  for hub in $(oc get evalhub -n "$hub_ns" -o name 2>/dev/null); do
    added="$(oc get "$hub" -n "$hub_ns" -o jsonpath='{.metadata.annotations.amortized\.ai/added-providers},{.metadata.annotations.amortized\.ai/added-provider}' 2>/dev/null)"
    # All in one patch, as install.sh adds them: each patch rolls the Hub out again, and each Hub
    # pod replaces the Hub's provider list with its own mounted providers when it starts, so with
    # one patch per provider a pod from an earlier rollout can start last and list a removed
    # provider again. Highest index first, so each removal leaves the earlier indexes in place.
    ops="$(oc get "$hub" -n "$hub_ns" -o jsonpath='{range .spec.providers[*]}{@}{"\n"}{end}' 2>/dev/null |
      awk -v added=",$added," 'NF && index(added, "," $0 ",") { print NR - 1 }' | sort -rn |
      awk '{ printf "%s{\"op\":\"remove\",\"path\":\"/spec/providers/%d\"}", (NR > 1 ? "," : ""), $1 }')"
    if [ -n "$ops" ]; then
      oc patch "$hub" -n "$hub_ns" --type json -p "[$ops]" || echo "   (couldn't take Amortized's providers out of $hub — continuing)"
    fi
    oc annotate "$hub" -n "$hub_ns" amortized.ai/added-providers- amortized.ai/providers-hash- \
      amortized.ai/added-provider- amortized.ai/provider-image- amortized.ai/providers- >/dev/null 2>&1 || true
  done
  # --wait: the EvalHub's finalizer lets the operator clean up its tenant namespaces first.
  helm uninstall evalhub-platform -n "$hub_ns" --wait --timeout 5m || echo "   (uninstall failed — continuing)"
  if [ "$(oc get ns "$hub_ns" -o jsonpath='{.metadata.labels.amortized\.ai/created-by}' 2>/dev/null)" = amortized-deploy ]; then
    oc delete ns "$hub_ns" --ignore-not-found
  else
    echo "   keeping namespace $hub_ns (install didn't create it)"
  fi
else
  echo "   (release not found — skipping)"
fi
# install applies the provider ConfigMaps before the release, so they can exist without it.
appns="$(oc get dscinitialization -o jsonpath='{.items[0].spec.applicationsNamespace}' 2>/dev/null || true)"
oc delete configmap -n "${appns:-redhat-ods-applications}" --ignore-not-found \
  -l amortized.ai/created-by=amortized-deploy,trustyai.opendatahub.io/evalhub-provider-type=system ||
  echo "   (couldn't delete Amortized's provider ConfigMaps — continuing)"

if [ "${SKIP_OPENSHELL:-0}" != "1" ]; then
  echo ">> [3/5] uninstall the OpenShell platform (ns '$OPENSHELL_NS')"
  bash "$HELM_DIR/openshell-platform/uninstall.sh" "$OPENSHELL_NS"
else
  echo ">> [3/5] SKIP_OPENSHELL=1 — leaving the shared OpenShell platform in place"
fi

echo ">> [4/5] delete the gateway namespace + every per-user amz-<user> namespace"
# Only amz-<user>-<hash> match ^amz- ; the preserved backends are amortized-* / *-amortized.
amz_ns="$(oc get ns -o name 2>/dev/null | sed 's|namespace/||' | grep -E '^amz-' || true)"
# shellcheck disable=SC2086  # word-splitting is intended (one arg per namespace)
oc delete ns "$GATEWAY_NS" $amz_ns --ignore-not-found

echo ">> [5/5] remove orphaned studio-gateway ClusterRoleBindings (subject namespace gone)"
for crb in $(oc get clusterrolebinding -o name 2>/dev/null | grep -iE 'studio-gateway' || true); do
  sns="$(oc get "$crb" -o jsonpath='{.subjects[0].namespace}' 2>/dev/null || true)"
  if [ -n "$sns" ] && ! oc get ns "$sns" >/dev/null 2>&1; then
    echo "   removing $crb (subject ns '$sns' no longer exists)"
    oc delete "$crb" --ignore-not-found
  fi
done

echo
echo "Done. PRESERVED: operator MLflow, ns amortized/amortized-jobs, amortized-u-*/*-amortized"
echo "backends, and all redhat-ods-* resources."
echo "Verify:  helm list -A  |  oc get ns | grep -E 'amz-|amortized-gateway|openshell'"
