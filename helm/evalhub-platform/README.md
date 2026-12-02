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
| ConfigMap `amortized-evalhub-provider`, in RHOAI's applications namespace | always | Amortized's task provider, with the adapter image by digest. |
| NetworkPolicy `<hub>-amortized-server` | always (`serverAccess.enabled`) | Lets Amortized servers in tenant namespaces reach the Hub API on 8443. |

With `evalhub.create: false` the release reuses the Hub already in its namespace. It then
creates only the provider ConfigMap and the NetworkPolicy. Either way, `install.sh` adds the
provider's ID to the Hub's `spec.providers`.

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
  appends `amortized` to `providers` outside Helm.
- **The provider in `spec.providers`.** The operator copies only listed providers.
  `install.sh` adds the ID when it's missing, marks the Hub with
  `amortized.ai/added-provider`, and sets `amortized.ai/provider-image` to the adapter digest
  so the operator copies a new adapter in. `uninstall.sh` removes the entry it added.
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
| `evalhub.provider.id` | `amortized` | the provider ID the server submits to |
| `evalhub.provider.namespace` | `redhat-ods-applications` | RHOAI's applications namespace, where the operator looks up system providers |
| `evalhub.provider.adapterImage` | | `ghcr.io/amortized-ai/evalhub-adapter@sha256:…` (a digest is required) |
| `evalhub.serverAccess.enabled` | `true` | the NetworkPolicy above |

## By hand

```bash
helm upgrade --install evalhub-platform helm/evalhub-platform -n amortized-evalhub --create-namespace \
  --set evalhub.mlflowTrackingUri=https://mlflow.redhat-ods-applications.svc:8443/mlflow \
  --set evalhub.provider.adapterImage=ghcr.io/amortized-ai/evalhub-adapter@sha256:<digest>
oc wait evalhub/evalhub -n amortized-evalhub --for=condition=Ready --timeout=5m
```

Then give studio-gateway the Hub (`studio-gateway.evalhub.url`, `.name`, `.namespace`).
