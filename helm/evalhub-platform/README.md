# evalhub-platform

Eval Hub for Amortized on RHOAI 3.6, as one Helm release in the Hub's namespace.
`helm/amortized-rhoai/install.sh` installs it after its read-only checks (see
[Eval Hub](../amortized-rhoai/README.md#eval-hub)); you don't normally run it by hand.

Requires RHOAI 3.6 or newer with the TrustyAI component on. RHOAI's TrustyAI operator
runs the Hub. This chart only declares it.

## What it creates

| Object | With `evalhub.create` | Purpose |
|---|---|---|
| `EvalHub` `evalhub` | `true` | A multi-tenant Hub. It serves every namespace labelled `evalhub.trustyai.opendatahub.io/tenant`; studio-gateway labels each user namespace. |
| Postgres (`evalhub-postgres` Deployment, PVC, Service) and Secret `evalhub-db` | `true`, `database.bundled` | The Hub's database. The password is generated once and kept on upgrades. |
| NetworkPolicy `<hub>-amortized-server` | always (`serverAccess.enabled`) | Lets Amortized servers in tenant namespaces reach the Hub API on 8443. |

With `evalhub.create: false` the release reuses the Hub already in its namespace. It then
creates only the NetworkPolicy.

Amortized's providers aren't in this chart. They're defined once, in the amortized chart
(`templates/evalhub.yaml`). `install.sh` renders them from the chart version the gateway
installs per user, applies them as system ConfigMaps in RHOAI's applications namespace and
lists their IDs in the Hub's `spec.providers`:

| ConfigMap | Provider ID | Amortized chart |
|---|---|---|
| `amortized-evalhub-task-provider` | `amortized` | every chart with Eval Hub |
| `amortized-evalhub-lm-eval-provider` | `amortized-lm-eval` | with benchmarks (amortized-ai/amortized#588) |
| `amortized-evalhub-lighteval-provider` | `amortized-lighteval` | with benchmarks (amortized-ai/amortized#588) |

## What the operator does (RHOAI 3.6)

- **The Hub.** It runs the Hub's Deployment, Service, TLS proxy and its own NetworkPolicy.
  It sets MLflow's workspace, token and CA on the Hub. This chart sets only
  `MLFLOW_TRACKING_URI`.
- **Tenant namespaces.** In each one it creates the job ServiceAccount
  `<hub>-<hub namespace>-job` and the Hub's job and user RBAC. It copies the MLflow CA
  bundle `<hub>-mlflow-ca-bundle` there too.
- **Providers.** For each ID in the Hub's `spec.providers`, it copies the ConfigMap labelled
  `trustyai.opendatahub.io/evalhub-provider-type=system` and
  `trustyai.opendatahub.io/evalhub-provider-name=<id>` from RHOAI's applications namespace
  into the Hub and mounts it with the built-in providers. It mounts tenant-labelled
  ConfigMaps in `providers/tenant/`, which Hub 1.0.3 doesn't read.

## Why each piece

- **No `providers` or `collections` in the `EvalHub` template.** They stay at the CRD
  defaults, RHOAI's built-in ones. An empty list doesn't stick: the operator's update drops
  it, the default returns, and the next `helm upgrade` conflicts on the field. `install.sh`
  appends Amortized's provider IDs to `providers` outside Helm.
- **The providers in `spec.providers`.** The operator copies only listed providers.
  `install.sh` adds each ID that's missing and marks the Hub with two annotations:
  `amortized.ai/added-providers` (the IDs it added) and `amortized.ai/providers-hash`
  (changes with their content, so the operator copies new content in). It labels each
  ConfigMap `amortized.ai/created-by=amortized-deploy` before applying it, so a failed step
  later on doesn't hide one. `uninstall.sh` removes the IDs it added, then deletes the
  ConfigMaps with that label.
- **The providers outside this release.** One copy: the amortized chart defines them.
  Rendering them from the gateway's chart version keeps the
  benchmark images and catalogs from the same release as the users' servers and their compat
  contract. The task adapter is still the digest `install.sh` resolves or a release file
  pins.
- **The NetworkPolicy.** The operator's own policy on the Hub admits only the router, the
  dashboard, the operator, Prometheus and evaluation jobs. Amortized's server calls the Hub
  API itself, which still checks every caller's token. Policies add up. On an operator that
  puts no policy on the Hub (RHOAI 3.5), this one alone would block everything else, so
  `install.sh` turns it off there.

## Values

| Value | Default | Meaning |
|---|---|---|
| `evalhub.create` | `true` | create the Hub, or reuse the one in this namespace |
| `evalhub.name` | `evalhub` | the `EvalHub` name; its Service is `https://<name>.<namespace>.svc:8443` |
| `evalhub.mlflowTrackingUri` | | RHOAI's MLflow (required with `create`) |
| `evalhub.database.bundled` | `true` | Postgres in this namespace |
| `evalhub.database.image` | `registry.redhat.io/rhel9/postgresql-15@sha256:9637dd2e…` (tag `9.9-1796084750`) | pinned by digest; runs under OpenShift's random UID |
| `evalhub.database.size` | `10Gi` | |
| `evalhub.database.existingSecret` | | with `bundled: false`: a Secret here with key `db-url` |
| `evalhub.serverAccess.enabled` | `true` | the NetworkPolicy above |

## By hand

```bash
helm upgrade --install evalhub-platform helm/evalhub-platform -n amortized-evalhub --create-namespace \
  --set evalhub.mlflowTrackingUri=https://mlflow.redhat-ods-applications.svc:8443/mlflow
oc wait evalhub/evalhub -n amortized-evalhub --for=condition=Ready --timeout=5m

# Amortized's providers, from the amortized chart version the gateway installs
helm template amortized-providers oci://ghcr.io/amortized-ai/charts/amortized --version <chart version> \
  --show-only templates/evalhub.yaml \
  --set evalhub.operator.createProviders=true \
  --set evalhub.operator.namespaceForProviders=redhat-ods-applications \
  --set evalhub.operator.taskAdapterImage=ghcr.io/amortized-ai/evalhub-adapter@sha256:<digest> |
  oc apply --server-side --field-manager=amortized-deploy -f -
oc patch evalhub evalhub -n amortized-evalhub --type json \
  -p '[{"op":"add","path":"/spec/providers/-","value":"amortized"}]'   # once per provider ID
```

Then give studio-gateway the Hub (`studio-gateway.evalhub.url`, `.name`, `.namespace`).
