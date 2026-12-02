# Eval Hub 1.0.3 on RHOAI 3.5.x — test clusters only

**Not supported.** Amortized's Eval Hub path targets RHOAI 3.6, which ships Hub 1.0.3 and an
operator that sets up tenant namespaces. This script is for test clusters still on RHOAI
3.5.x. It changes an RHOAI-owned resource (the `rhods-operator` Subscription).

RHOAI 3.5.x ships Hub 1.0.0, which drops fields Amortized relies on. Its operator also
leaves out two things Hub 1.0.3 needs in each tenant namespace.

| Command | What it does |
|---|---|
| `override` | Sets `RELATED_IMAGE_ODH_EVAL_HUB_IMAGE` in the `rhods-operator` Subscription to the Hub 1.0.3 image, keeping its other variables, and makes every `EvalHub` reconcile. |
| `tenants` | In every namespace labelled `evalhub.trustyai.opendatahub.io/tenant`: a Role and RoleBinding `evalhub-1-0-3` that give the Hub's ServiceAccount `networkpolicies` and `jobs get/patch`, and the ConfigMap `<hub>-mlflow-ca-bundle` from the service CA. Re-run it after new users are provisioned. |
| `undo` | Removes everything `tenants` created, and the Subscription variable if `override` set it. A variable set by hand stays; `undo` prints the command to remove it. |

Every command refuses unless the cluster runs RHOAI 3.5.x (`undo` runs anywhere), and
takes `--dry-run` to print the changes instead.
Created objects carry the label `amortized.ai/hack=rhoai35-hub103`.

```bash
./rhoai35-hub103.sh override --dry-run
./rhoai35-hub103.sh override
cd ../../helm/amortized-rhoai
EVALHUB_ALLOW_RHOAI35=1 ./install.sh amortized-gateway
# after users have logged in once:
../../hack/rhoai-3.5-hub-1.0.3/rhoai35-hub103.sh tenants
```

| Variable | Default |
|---|---|
| `HUB`, `HUB_NS` | the cluster's only multi-tenant `EvalHub` |
| `HUB_IMAGE` | `quay.io/evalhub/evalhub@sha256:bcd1ff16…` (Hub 1.0.3, tested) |

With `EVALHUB_ALLOW_RHOAI35=1`, install accepts RHOAI 3.5.x only after it reads Hub 1.0.3
from the Hub image. It also skips the chart's NetworkPolicy, because the 3.5 operator puts
none on the Hub.
