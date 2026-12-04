# amortized-rhoai

The **RHOAI tier** for Amortized — surfaces Studio as an **embedded nav item** in the
RHOAI dashboard, backed by per-user provisioning. Two Helm releases (both via
`install.sh`), because OpenShell is shared cluster infra that belongs in its own namespace:

1. **openshell-platform** → the `openshell` namespace (agent-sandbox CRD + OpenShell
   gateway + privileged SCC). Cluster-admin, once per cluster.
2. **amortized-rhoai** (this chart) → the gateway namespace:
   - **studio-gateway** (subchart) — the shared-tier per-user provisioner (oauth-proxy +
     embedded Studio SPA + `/federated` plugin proxy). On first hit it installs the
     **core app chart per user** from OCI and creates their OpenShell-sandboxed Morty.
   - **openshell-client-tls copy** (hook) — copies the OpenShell mTLS client cert from
     the `openshell` namespace into this release's namespace (a Secret can't be mounted
     cross-namespace). Fully automated — no manual `oc` copy.
   - **nav registration** (hook) — registers `amortizedStudio` in the dashboard's
     `MODULE_FEDERATION_CONFIG`, routed through the gateway.

The per-user core app stack is **pulled from OCI at runtime** by the gateway
(`oci://ghcr.io/amortized-ai/charts/amortized`), not bundled here — so the standalone
core chart stays intact and independently installable by non-RHOAI users:

```bash
# non-RHOAI users, unchanged and unaffected by anything here:
helm install amortized oci://ghcr.io/amortized-ai/charts/amortized
```

## Prerequisites (the cluster-admin facts)

**cluster-admin, once per cluster.** In practice admin is required — the installer creates
cluster-scoped RBAC that grants the gateway its per-user provisioning powers, which K8s
escalation prevention only allows if the installer already holds them. The per-resource
breakdown (useful for a security review) is what that decomposes into:

| Scope | Verbs / resources | Why |
|-------|-------------------|-----|
| Cluster | create `CustomResourceDefinitions` | OpenShell's `sandboxes.agents.x-k8s.io` CRD |
| Cluster | create `SecurityContextConstraints` | OpenShell's privileged SCC for the agent-sandbox |
| Cluster | create `ClusterRoles` + `ClusterRoleBindings` | agent-sandbox controller + gateway per-user provisioning RBAC |
| Cluster | create `Namespaces` | `openshell`, the gateway ns, and runtime `amz-<user>-<hash>` |
| `redhat-ods-applications` | get/patch/update the `rhods-dashboard` Deployment; get the `federation-config` ConfigMap; create `Roles`/`RoleBindings` | nav registration, via a tightly-scoped SA |
| gateway ns | create `ServiceAccounts`, `Secrets`, `ConfigMaps`, `Services`, `Deployments`, `Jobs`, `Roles`, `RoleBindings`, `Routes` | the gateway + plugin + hook resources |
| `openshell` | get `Secrets`; create `Roles`/`RoleBindings` | copy the `openshell-client-tls` cert into the gateway ns |

(Uninstall needs the `delete` equivalents of the cluster-scoped items.)

Also required:

- A running **RHOAI dashboard** (`rhods-dashboard` in `redhat-ods-applications`; for ODH
  set `navRegistration.dashboard.*` to `odh-dashboard` / `opendatahub`).
- The **RHOAI operator MLflow** reachable (enterprise mode) — auto-discovered from the
  `app=mlflow,component=mlflow` Service, or set `studio-gateway.mlflow.*`.
- **Network egress** to pull (in-cluster) the public artifacts: `ghcr.io/amortized-ai/studio-gateway`,
  `ghcr.io/amortized-ai/amortized-studio`, and `oci://ghcr.io/amortized-ai/charts/amortized`.
- **Tooling** on the operator's machine: `oc` (logged in) + `helm` v3+.
- Model-provider creds for Morty. Only the **Vertex GCP project** is set at install time
  (`--set studio-gateway.morty.googleCloudProject=...`, optional `vertexLocation`). All
  credentials — the **Vertex ADC** and **OpenAI / Anthropic / MaaS / EnMaaS** keys — are
  added per-user at runtime via the Studio **Settings** (BYOK); none is an install prereq.
  (An optional gateway `morty-adc` secret can seed Vertex as the default chat model.) See
  `studio-gateway` values.
- **GPUs per user** default to `1` (`studio-gateway.gpuPerUser`, a per-user ResourceQuota the
  provisioner applies) — set it at install time for larger jobs.

`openshell-client-tls` is **not** a manual step — the OpenShell install generates it in
the `openshell` namespace and this chart's hook copies it in.

## Pre-flight (check before you install)

`preflight.sh` is **read-only** (`oc auth can-i` / `oc get` / `helm show` only — it changes
nothing). **`install.sh` runs it automatically as a fail-fast gate** and aborts before any
cluster change if a required check fails (bypass with `SKIP_PREFLIGHT=1`). You can also run
it standalone after `oc login`:

```bash
./preflight.sh amortized-gateway
```

It prints a per-resource pass/fail (a non-admin sees exactly which grant is missing and the
`oc auth can-i` to reproduce it), honors the same knobs as `install.sh` (`OPENSHELL_NS`,
`SKIP_OPENSHELL`, `DASHBOARD_NS`/`DASHBOARD_DEPLOY`, `MLFLOW_TRACKING_URI`, the `EVALHUB*`
knobs below), and exits non-zero if any required check fails — so it also works as a CI gate.

## Install

```bash
./install.sh amortized-gateway \
  --set studio-gateway.chart.version=0.2.0 \
  --set studio-gateway.morty.googleCloudProject=<gcp-project>
```

`install.sh` runs three releases: OpenShell into `openshell` with the SCC `--set …=null`
flags, then the Eval Hub (below), then this chart into the gateway namespace pointed at the
OpenShell namespace.
It **auto-discovers the operator MLflow** (the `app=mlflow,component=mlflow` Service) and
wires `mlflow.trackingUri`/`upstream` — override with `--set studio-gateway.mlflow.trackingUri=...`
if your cluster differs; if none is found it warns (enterprise mode needs one).

- OpenShell already installed? `SKIP_OPENSHELL=1 ./install.sh amortized-gateway …`
- Different OpenShell namespace? `OPENSHELL_NS=my-openshell ./install.sh …`

## Eval Hub

Amortized can run evaluations on RHOAI's Eval Hub instead of its own engine.
`install.sh` sets it up as step 2 with the [`evalhub-platform`](../evalhub-platform/README.md)
chart and passes the Hub's address to the gateway. It needs **RHOAI 3.6 or newer** and
**Hub 1.0.3 or newer**. RHOAI 3.6 ships Hub 1.0.3, and its TrustyAI operator sets up each
user namespace for the Hub. Newer versions pass with a warning: they aren't tested.

| `EVALHUB` | When the checks pass | When a check fails |
|---|---|---|
| `auto` (default) | install or reuse the Hub | print why, continue with Hub off |
| `on` | install or reuse the Hub | abort (pre-flight fails) |
| `off` | skip | skip |

With Hub off, evaluations run on Amortized's native engine.

| Check | Fails when |
|---|---|
| TrustyAI | no `evalhubs.trustyai.opendatahub.io` CRD |
| RHOAI version | below 3.6 (DSCInitialization `status.release.version`) |
| Hub version | below 1.0.3 (the Hub image's `org.opencontainers.image.version`; for RHOAI's own image, the version that RHOAI release ships) |
| Which Hub | several multi-tenant Hubs and no `EVALHUB_NAMESPACE`; or `EVALHUB_NAMESPACE` asks for a second one |
| Reused Hub | not `Ready` |
| MLflow | no RHOAI MLflow found |
| Task adapter | `:latest` can't be resolved to a digest and nothing pins one |
| Providers | the amortized chart the gateway installs predates Eval Hub, or can't be rendered (not published, no registry access) |
| Database | the database Secret (`EVALHUB_DB_SECRET`, or the one the Hub already uses), with key `db-url`, isn't in the Hub namespace |
| Privileges | can't create the chart's objects in the Hub namespace, or create and patch ConfigMaps in RHOAI's applications namespace |

Which Hub:

- **Reuse.** The cluster's only multi-tenant `EvalHub` is reused (one that install created
  stays managed as created). The release adds a NetworkPolicy that lets Amortized servers
  reach the Hub.
- **Create.** With none, it creates `evalhub` in `amortized-evalhub`, with its own Postgres.
  To use an existing database instead, create the namespace and a Secret there with the key
  `db-url` (`postgresql://user:password@host:5432/db?sslmode=require`), then set
  `EVALHUB_DB_SECRET` to its name.
- `EVALHUB_NAMESPACE` / `EVALHUB_NAME` pick another Hub or place.

Either way, Amortized's providers come from the amortized chart the gateway installs per user
(`studio-gateway.chart`, so a release file's `chart.version` pins them too): the task
provider, and the lm-eval and LightEval benchmark providers in charts that have them.
`install.sh` renders them, applies them as system ConfigMaps in RHOAI's applications
namespace, and adds their IDs to the Hub's `spec.providers`, which restarts the Hub.
Each ConfigMap is labelled `amortized.ai/created-by=amortized-deploy`; `uninstall.sh`
takes the IDs out, then deletes the ConfigMaps with that label.

Other knobs:

| Knob | Default | Meaning |
|---|---|---|
| `EVALHUB_ADAPTER_IMAGE` | `ghcr.io/amortized-ai/evalhub-adapter:latest`, resolved to its digest | the task adapter; a release file pins it as `evalhub.provider.adapterImage` |
| `EVALHUB_CHART` | the gateway's `chart.oci` | where Amortized's providers are rendered from: an OCI chart, or a local chart directory (e.g. `deploy/helm/amortized` in an amortized checkout) |
| `EVALHUB_CHART_VERSION` | the gateway's `chart.version` (empty: the newest) | its version; ignored for a local directory |
| `EVALHUB_DB_SECRET` | unset (bundled Postgres; on a re-run, the database the Hub already uses) | a created Hub uses the database in this Secret; ignored when a Hub is reused |
| `EVALHUB_WAIT` | `300` | seconds to wait for the Hub to be `Ready` |
| `EVALHUB_ALLOW_RHOAI35` | unset | `1` accepts RHOAI 3.5.x once Hub 1.0.3 is in place; test clusters only, see [`hack/rhoai-3.5-hub-1.0.3`](../../hack/rhoai-3.5-hub-1.0.3/README.md) |

`install.sh` never changes RHOAI's own Hub image.

The gateway applies the Hub settings to users it provisions from then on. Each such user
gets a namespace labelled as a Hub tenant, and their own MinIO for the Hub's staging bucket
(`studio-gateway.minio.*`). Users whose stack was already running keep the native engine
until their stack is installed again.

## The embedded-nav caveat (documented for users)

The registration sets `MODULE_FEDERATION_CONFIG` as a literal on the dashboard
Deployment — the SME-sanctioned path today, **but it forces the dashboard operator into
`Ready=False` for as long as the plugin is registered** (it cannot reconcile / heal /
upgrade the dashboard until uninstalled). The pre-delete hook removes the entry and
restores the operator to `Ready=True`. (A future RHOAI release is expected to add a
durable dedicated-ConfigMap path; adopt it when it ships.)

## Uninstall

```bash
./uninstall.sh amortized-gateway
```

The counterpart to `install.sh` — removes **only** what the install creates and **preserves
the enterprise MLflow** and other users' backends. It runs:

1. `helm uninstall amortized-rhoai -n <gateway-ns>` — pre-delete hooks de-register the nav
   (dashboard reverts to the `federation-config` ConfigMap baseline; operator back to
   `Ready=True`) and delete the copied `openshell-client-tls` Secret.
2. The `spec.providers` entries install added to the Hub, then `helm uninstall
   evalhub-platform` — the Hub and its database if install created them, or only the
   NetworkPolicy on a reused Hub. The Hub namespace is deleted only if install created it.
   Last, Amortized's provider ConfigMaps in RHOAI's applications namespace (by their label).
3. `openshell-platform/uninstall.sh <openshell-ns>` — the Sandbox CRs, the `openshell-platform`
   release, the `sandboxes.agents.x-k8s.io` CRD, and ns `<openshell-ns>` + `agent-sandbox-system`.
   (Plain `helm uninstall` leaves the CRD + namespace behind — hence the script.)
4. `oc delete ns <gateway-ns>` and every per-user `amz-<user>-<hash>` namespace (each holds
   a core `amortized` release).
5. Removes orphaned `studio-gateway` ClusterRoleBindings whose subject namespace is gone.

Knobs: `OPENSHELL_NS=…` (default `openshell`); `SKIP_OPENSHELL=1` to leave the shared
OpenShell platform in place.

**Preserved (never touched):** the operator/enterprise MLflow, ns `amortized` /
`amortized-jobs`, other users' `amortized-u-*` / `*-amortized` backends, all
`redhat-ods-*` resources, and a Hub that install reused.

## Known gaps (scaffold TODOs)

- **Plugin frontend is not yet a subchart.** The MF remote bundle (served at
  `/federated`) is a companion deploy today (a reference deployment builds it in-cluster; the
  `oci://quay.io/rh-ai-community-plugins/amortized-studio-chart` ref is not anon-pullable).
  Point `studio-gateway.pluginUpstream` at it, or fold the bundle into the gateway image.
- **Hook images** (`navRegistration.image`, `openshellClientTls.image`) must have `oc`
  + `python3`. Default `quay.io/openshift/origin-cli` is assumed to; override if not.
- **MF-config entry shape** here is the flat `remoteEntry`/`service`/`proxy` form proven
  on RHOAI 3.5. Older dashboards may expect `backend`/`proxyService`; adjust the
  `amortized-rhoai.navEntry` helper if needed.
