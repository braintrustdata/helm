# Braintrust Helm Chart

## Prerequisites

This helm chart requires a Kubernetes secret named `braintrust-secrets` to exist in the namespace where the chart is installed. Azure users will automatically sync secrets from Azure Key Vault into Kubernetes (see below for details). AWS and Google users will need to manually create and manage the `braintrust-secrets` Kubernetes secret.

## Required Secrets

The `braintrust-secrets` secret must contain the following keys:

| Secret Key | Description | Format |
|------------|-------------|--------|
| `REDIS_URL` | Redis connection URL | `redis://<host>:<port>` |
| `PG_URL` | PostgreSQL connection URL | `postgres://<username>:<password>@<host>:<port>/<database>` (append `?sslmode=require` if using TLS) |
| `BRAINSTORE_LICENSE_KEY` | Brainstore license key | Valid Brainstore license key from the Braintrust Data Plane settings page |
| `FUNCTION_SECRET_KEY` | Random string for encrypting function secrets | Random string |
| `AZURE_STORAGE_CONNECTION_STRING` | Azure storage connection string | Valid Azure storage connection string (only required if `cloud` is `azure`) |
| `GCS_ACCESS_KEY_ID` | Google HMAC Access ID string | Valid S3 API Key Id (only required if `cloud` is `google` and if `enableGcsAuth` is `false`) |
| `GCS_SECRET_ACCESS_KEY` | Google HMAC Secret string | Valid S3 Secret string (only required if `cloud` is `google` and if `enableGcsAuth` is `false`) |

## Optional: Loop Runtime

Set `loopRuntime.enabled: true` to run Loop Runtime on GKE (`cloud: google`).
On AWS it runs on ECS through the Terraform module. Sandboxes run on Sandbox
Service workers in a separate GKE cluster; see
[examples/gke-loop-runtime](examples/gke-loop-runtime/README.md). The Terraform
outputs `gke_isolated_workers` and `loop_runtime_service_account` require GCP
data-plane module v2.0.0 or newer.

## Azure Key Vault Driver Integration

If you're using Azure, the Azure Key Vault CSI driver is default enabled and will automatically sync secrets from Azure Key Vault into Kubernetes. This eliminates the need to manually create and manage the `braintrust-secrets` Kubernetes secret.

To enable this feature:

1. Configure your Key Vault details:

   ```yaml
   azure:
     keyVaultName: "your-keyvault-name"
     keyVaultCSIclientID: "your-client-id" # This should come from the terraform module
     tenantId: "your-tenant-id"
   ```

2. Optionally map your Key Vault secret names to the required Kubernetes secret keys. This is only required if you aren't using our terraform module. The defaults assume you are using the Braintrust terraform module to deploy the base infrastructure.

   ```yaml
   azureKeyVaultDriver:
     secrets:
       - keyVaultSecretName: "your-redis-secret-name"
         kubernetesSecretKey: "REDIS_URL"
         keyVaultSecretType: "secret"
       # ... other secret mappings
   ```

The CSI driver will:

1. Mount the secrets from Key Vault into your pods
2. Automatically sync them to the `braintrust-secrets` Kubernetes secret
3. Keep the secrets in sync as they change in Key Vault

## Optional: Enterprise certificate authority (CA) bundle for user-code runtimes

Requires Data Plane / API image **v2.9.0** or later.

If your organization uses private or enterprise CAs, you can provide a dedicated Secret for a CA bundle and configure the API container, plus user-code runtimes that inherit environment from it, to trust that bundle.

This feature:

1. Uses a separate Secret for the CA bundle.
2. Mounts only the configured Secret key via `items` (not the full Secret).
3. Does not modify files under the system certificate store; clients that honor the configured env vars will trust the mounted bundle instead of (or in addition to) system defaults.
4. Does not require root.
5. Sets standard CA bundle environment variables on the API container (`NODE_EXTRA_CA_CERTS`, `REQUESTS_CA_BUNDLE`, `SSL_CERT_FILE`, `CURL_CA_BUNDLE`, `AWS_CA_BUNDLE`, and `PIP_CERT`).

Example values:

```yaml
api:
  customCA:
    enabled: true
    secretName: braintrust-runtime-ca
    secretKey: ca-bundle.pem
    mountPath: /etc/braintrust/runtime-ca
    filename: ca-bundle.pem
```

Create the Secret before installing or upgrading the chart:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: braintrust-runtime-ca
type: Opaque
stringData:
  ca-bundle.pem: |
    -----BEGIN CERTIFICATE-----
    ...
    -----END CERTIFICATE-----
```

The configured key should contain a full CA bundle, not only your private CA chain. Several of the environment variables set by this feature cause clients to use the configured file as their CA bundle, so include the public root certificates your workloads still need along with your enterprise root and intermediate certificates.

`NODE_EXTRA_CA_CERTS` appends to the default trust store in Node.js, while `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, and `CURL_CA_BUNDLE` typically replace the default bundle for OpenSSL, Python, and curl clients. Because all of these variables point at the same mounted file, behavior can differ by runtime: a bundle with only your enterprise CA may work for Node.js user code but break Python or curl outbound HTTPS unless public roots are included.

Kubernetes limits each Secret to 1 MiB. A normal combined CA bundle is typically well below that limit, but very large enterprise bundles should be checked before rollout.

## GKE with Local SSDs

GKE Autopilot is the preferred solution for new Braintrust deployments. GKE Standard is supported when customer requirements prevent Autopilot use.

Braintrust requires local SSDs for maximum disk performance. Configuration varies depending on whether you're using GKE Autopilot or Standard mode.

### GKE Autopilot

For Autopilot clusters, simply set the mode and the chart will automatically configure local SSDs:

```yaml
cloud: "google"

google:
  mode: "autopilot"
  autopilotMachineFamily: "c4"  # Machine family that supports local SSDs

brainstore:
  reader:
    volume:
      size: "375Gi"  # Local SSDs come in 375Gi increments (375, 750, 1125, etc.)
    resources:
      requests:
        cpu: "8"
        memory: "32Gi"
  writer:
    volume:
      size: "375Gi"
    resources:
      requests:
        cpu: "32"
        memory: "128Gi"
```

**What happens:**
- Autopilot automatically provisions C4 nodes with local SSDs
- Node selectors are added automatically (including `compute-class: Performance` for dedicated nodes)
- Ephemeral-storage requests ensure proper SSD allocation
- Each brainstore pod gets its own dedicated node with full access to local SSDs

**Supported machine families:** c4, c4d

If you need the request to cover more than the cache volume alone, set an explicit total pod-local storage budget:

```yaml
brainstore:
  reader:
    volume:
      size: "900Gi"
    ephemeralStorage:
      request: "905Gi"  # cache + /tmp (if enabled) + logs/writable-layer overhead
```

### GKE Standard Mode

The Terraform module creates separate services and Brainstore pools. Brainstore uses a bundled Local SSD machine type without a disk count input.

The stable `braintrust/workload` label connects Helm selectors to Terraform pools, including replacement pools with generated GKE names.
The Terraform map key sets the label unless the pool sets `workload`. The `services` and `brainstore` values match the selectors below.
A replacement pool with `workload = "brainstore"` receives Brainstore pods before the source pool is deleted.

The example enables PDBs for node eviction. Existing pools need deletion protection before a hardware replacement.
See [Optional disruption budgets](#optional-disruption-budgets) for the preparation sequence and limits.

**Configure the Helm chart:**
   ```yaml
   cloud: "google"

   google:
     mode: "standard"

   api:
     podDisruptionBudget:
       enabled: true
       maxUnavailable: 1
     nodeSelector:
       braintrust/workload: "services"

   aiGateway:
     nodeSelector:
       braintrust/workload: "services"

   brainstore:
     reader:
       podDisruptionBudget:
         enabled: true
         maxUnavailable: 1
       nodeSelector:
         braintrust/workload: "brainstore"
       resources:
         requests:
           cpu: "44"
           memory: "160Gi"
       # Prevent readers and writers from sharing nodes
       affinity:
         podAntiAffinity:
           requiredDuringSchedulingIgnoredDuringExecution:
             - labelSelector:
                 matchExpressions:
                   - key: app
                     operator: In
                     values:
                       - brainstore-reader
                       - brainstore-writer
               topologyKey: kubernetes.io/hostname
     fastreader:
       podDisruptionBudget:
         enabled: true
         maxUnavailable: 1
       nodeSelector:
         braintrust/workload: "brainstore"
     writer:
       podDisruptionBudget:
         enabled: true
         maxUnavailable: 1
       nodeSelector:
         braintrust/workload: "brainstore"
       resources:
         requests:
           cpu: "44"
           memory: "160Gi"
       # Prevent readers and writers from sharing nodes
       affinity:
         podAntiAffinity:
           requiredDuringSchedulingIgnoredDuringExecution:
             - labelSelector:
                 matchExpressions:
                   - key: app
                     operator: In
                     values:
                       - brainstore-reader
                       - brainstore-writer
               topologyKey: kubernetes.io/hostname
   ```

The configuration has these effects:

- Pods use the stable labels to select eligible nodes.
- Brainstore uses Local SSD storage through `emptyDir` volumes.
- Anti-affinity separates readers and writers across nodes. It does not exclude other workloads from those nodes.
- Separate PDBs limit voluntary evictions for each role.
- A single writer can stop briefly during a drain.

## AWS EKS Local Storage

On EKS, Brainstore uses Kubernetes-managed `emptyDir` volumes for cache storage. To make scheduling reflect the real local-disk budget, set `brainstore.<role>.ephemeralStorage.request` for each Brainstore role.

Size the request for the pod's full local-storage usage:
- cache `emptyDir`
- optional `/tmp` `emptyDir`
- container logs
- writable layer overhead

When you enable `tmpVolume`, make sure the `ephemeralStorage.request` still covers that extra space.

## GKE API Autoscaling

The API can autoscale on GKE using a Horizontal Pod Autoscaler backed by GKE's native `AutoscalingMetric` resource. When enabled, each API pool scales on three signals - CPU (scoped to the `api` container via `ContainerResource`, so sidecars are excluded), Node.js event-loop utilization, and mean event-loop delay.

This is underpinned by a **Preview (Pre-GA)** GKE feature. It requires:

- Braintrust API / data plane **v2.9.0** or later (Prometheus `/metrics` on the API health server)
- GKE **1.35.1-gke.1396000** or later
- The Performance HPA profile and the Autoscaling API enabled on the cluster
- `roles/autoscaling.metricsWriter` granted to all node service accounts
- The Autoscaling API included in your service perimeter when using VPC Service Controls

See [Expose custom metrics for autoscaling](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/expose-custom-metrics-autoscaling) for more details on `AutoscalingMetric` in GKE.

Enable it in your values:

```yaml
api:
  autoscaling:
    enabled: true
    minReplicas: 4
    maxReplicas: 50
```

When enabled for a pool, that pool's `replicas` setting is ignored and the HPA controls the replica count. With `api.workloadIsolation.enabled`, ingest and background pools inherit these settings and can override `minReplicas` / `maxReplicas` under `api.workloadIsolation.<pool>.autoscaling`.

## GKE Brainstore Writer Autoscaling

Brainstore writers can autoscale on GKE with a Horizontal Pod Autoscaler (HPA) and a GKE `AutoscalingMetric` resource. The HPA reads these gauges from the writer `/metrics` endpoint. The chart turns on this endpoint.

| Gauge | Default |
| --- | --- |
| `brainstore_indexing_permits_utilization` | Add writers above 0.95. Remove a writer below 0.7, if the remaining writers stay below 0.825. |
| `brainstore_backfill_compaction_queue_size` | Target of 15 queued compactions for each writer |
| `brainstore_backfill_merge_loop_segments` | Target of 400 segments |

The default targets fit most deployments. If you need help with the sizing of these values for your workload, contact Braintrust support.

Permit utilization is the main signal. The queue and merge gauges catch backlogs that utilization does not show. Small pools need a lower utilization before they remove a writer. For example, 2 writers scale down only below about 0.41. The HPA adds writers quickly and removes them slowly, one writer at most every 15 minutes. During a large backlog, the writers can grow to `maxReplicas`. Set `maxReplicas` to the highest writer count that you accept.

This feature requires:

- GKE **1.37.0-gke.3100000** or later for Pod metrics in `AutoscalingMetric`. A preview is available from 1.36.4-gke.1247000.
- The Performance HPA profile and the Autoscaling API enabled on the cluster.
- `roles/autoscaling.metricsWriter` granted to all node service accounts.
- The Autoscaling API included in your service perimeter when you use VPC Service Controls.
- Brainstore `vX.Y.Z` or later.

<!-- TODO(INF-1002): replace vX.Y.Z with the first Brainstore release that serves the writer gauges. -->

Enable it in your values:

```yaml
brainstore:
  writer:
    autoscaling:
      enabled: true
      minReplicas: 2
      maxReplicas: 10
```

When autoscaling is enabled, the HPA controls the replica count and the chart ignores `brainstore.writer.replicas`.

To move from a fixed writer count to autoscaling:

1. Upgrade Brainstore to `vX.Y.Z` or later.
2. Set `minReplicas` to at least your current `brainstore.writer.replicas`.
3. Set `enabled: true` and run `helm upgrade`. Helm keeps the current writer count.
4. Run `kubectl get hpa brainstore-writer`. Make sure that the metric values are not `<unknown>`.

If you use Argo CD or another tool that runs `helm template`, the first sync briefly sets the writers to 1 pod. Then the HPA restores `minReplicas`.

Do not use `helm rollback` while writer autoscaling is enabled. A rollback restores the writer count saved in that revision, and it can stop several writers at once. Instead, run `helm upgrade` with the earlier chart version and values. An upgrade keeps the current writer count.

To turn off autoscaling, set `enabled: false`. The chart deletes the HPA and the `AutoscalingMetric`, and it sets the Deployment to `brainstore.writer.replicas`.

## AI Gateway Autoscaling

The AI Gateway autoscales by default at 70% CPU and 75% memory, the same as the AWS module. `minReplicas` defaults to `aiGateway.replicas` (2) and `maxReplicas` to the larger of 6 and `minReplicas`, so a custom `replicas` count is kept as the floor. It needs metrics-server, which GKE and AKS include; without it the gateway stays at `minReplicas`. Set `aiGateway.autoscaling.enabled: false` to use a fixed `aiGateway.replicas`.

Turning on autoscaling for a running gateway briefly drops it to 1 replica, for roughly 30-60 seconds: up to about 15 seconds for the HPA to restore the count, then image pull and the readiness delay. Setting `aiGateway.autoscaling.enabled: false` only postpones this until autoscaling is turned on.

## API workload isolation

`api.workloadIsolation.enabled` creates fixed-capacity `braintrust-api-ingest`
and `braintrust-api-background` Deployments and Services alongside the existing
default `braintrust-api` pool. The pools share the same image and base
configuration, while allowing independent replicas, resources, probes, rollout
settings, environment overrides, topology spreading, and disruption budgets.

The product-owned route contract is defined in
[`files/contracts/api-workload-isolation-routes.yaml`](files/contracts/api-workload-isolation-routes.yaml).
An ingress or gateway must preserve `braintrust-api` as its default backend and
route these paths:

| Pool | Paths |
| --- | --- |
| `braintrust-api` (default) | All requests not matched by an explicit ingest or background route |
| `braintrust-api-ingest` | `POST /logs3`, `POST /otel/v1/traces`, `POST /attachment`, `POST /attachment/status`, `POST /v1/ingest/vercel/logs` |
| `braintrust-api-background` | `POST /v1/eval`, `POST /v1/eval/*`, `POST /function/eval`, `POST /function/sandbox`, `POST /function/use`, `POST /function/invoke-async-batch`, `POST /function/insert-functions`, `POST /automation/logs/trigger`, `POST /automation/trigger`; all methods for `/v1/proxy/chat/completions`, `/v1/proxy/responses` |

By default, Brainstore's internal `BRAINSTORE_AI_PROXY_URL` targets the
background Service while isolation is enabled. For an existing deployment,
first create the pools with
`api.workloadIsolation.brainstoreAiProxyToBackground: false`, and keep public
paths on the default Service. Verify the background pool is ready, then route
the classified public paths and set `brainstoreAiProxyToBackground: true` in a
later release. To roll back, first return both the public paths and
`brainstoreAiProxyToBackground` to the default API Service and verify it is
serving them. Only then disable workload isolation in the chart; the chart
cannot update an external ingress or gateway on its own.

When using the chart-managed Istio `VirtualService`, set
`virtualService.workloadIsolation.enabled: true` during the second release.
The chart then renders the same product-owned route contract ahead of the
existing `virtualService.http` rules, which remain available for fallback or
custom routing of non-classified paths. The product-owned routes take
precedence, so do not use `virtualService.http` to override a classified path.
This option requires both `virtualService.enabled: true` and
`api.workloadIsolation.enabled: true`. It preserves the AWS route methods:
ingest, eval, function, and automation routes match `POST`; proxy routes match
all methods. GKE Ingress cannot route by method, so its equivalent integration
classifies matching paths for all methods.

Pools use fixed replica counts by default (`api.replicas` and
`api.workloadIsolation.<pool>.replicas`). On GKE, enable `api.autoscaling` to
let each pool scale independently instead.

## Brainstore Rollout Controls

Brainstore readers, fast readers, writers, and automation writers have
independently configurable Deployment strategies and readiness dwell times. These controls let operators
limit how many replacement pods start together and require replacements to
remain Ready before an upgrade continues. This can reduce simultaneous cache
warm-up, object-storage, scheduling, and compaction pressure in cache-heavy or
high-throughput deployments.

The defaults preserve the rollout behavior from earlier chart versions:

- `strategy.type: RollingUpdate`
- `strategy.rollingUpdate.maxSurge: 100%`
- `strategy.rollingUpdate.maxUnavailable: 0`
- `minReadySeconds: 0`
- `progressDeadlineSeconds: 600`

Upgrading the chart without overriding these values does not change rollout
pacing. This feature also does not change the pod template, so it does not
restart Brainstore pods by itself. Custom settings take effect the next time a
pod-template change triggers a rollout.

Cache-heavy or high-throughput deployments can use a longer readiness dwell:

```yaml
brainstore:
  writer:
    minReadySeconds: 300
    progressDeadlineSeconds: 900
    strategy:
      type: RollingUpdate
      rollingUpdate:
        maxSurge: 1
        maxUnavailable: 0
  reader:
    minReadySeconds: 120
    progressDeadlineSeconds: 600
    strategy:
      type: RollingUpdate
      rollingUpdate:
        maxSurge: 1
        maxUnavailable: 0
  fastreader:
    minReadySeconds: 120
    progressDeadlineSeconds: 600
    strategy:
      type: RollingUpdate
      rollingUpdate:
        maxSurge: 1
        maxUnavailable: 0
```

The same `strategy`, `minReadySeconds`, and `progressDeadlineSeconds` settings
are available under each Brainstore role. `progressDeadlineSeconds` must be
greater than `minReadySeconds`; the chart rejects an invalid pairing. Keep
enough deadline margin for scheduling, image pulls, startup, and the readiness
dwell.

A longer dwell reduces rollout pressure but does not prove that a pod's local
cache is fully warm; monitor workload health until the rollout has converged.
`maxUnavailable: 0` also requires enough cluster capacity for the configured
surge.

Slow rollouts extend the period during which old and new Brainstore versions
run together. Follow version-specific upgrade guidance and do not change
`brainstoreWalFooterVersion` in the same upgrade as an image version bump,
except where the documented data plane 2.0 upgrade sequence explicitly permits
it. See the [data plane 2.0 upgrade guide](https://docs.braintrust.dev/admin/self-hosting/upgrade/v2).

Setting `strategy.type: Recreate` stops all pods in that Brainstore role before
creating replacements. This causes a complete role outage and, with the default
single writer, pauses background processing until the replacement becomes
Ready.

These settings pace Deployment rollouts only. Optional PodDisruptionBudgets protect voluntary evictions such as node drains.
Neither mechanism protects against node failure.

## Optional disruption budgets

Brainstore readers, fast readers, and writers each support an optional PDB.
PDBs default to disabled on every cloud. Each enabled role defaults to `maxUnavailable: 1`.
The budget permits a single writer to stop briefly. Replicated roles retain all but one healthy replica during permitted evictions.

```yaml
brainstore:
  reader:
    podDisruptionBudget:
      enabled: true
      maxUnavailable: 1
  fastreader:
    podDisruptionBudget:
      enabled: true
      maxUnavailable: 1
  writer:
    podDisruptionBudget:
      enabled: true
      maxUnavailable: 1
api:
  podDisruptionBudget:
    enabled: true
    maxUnavailable: 1
```

The API retains its existing `minAvailable` behavior unless `maxUnavailable` is set. An explicit maximum takes precedence over the inherited minimum.
Each role has an independent budget. Evictions can proceed simultaneously across roles.
Readiness probes determine healthy replicas for PDBs. Deployment `minReadySeconds` does not delay PDB eviction permission.
The GKE Standard example enables these budgets. Existing EKS and AKS defaults remain unchanged.
GKE requires deletion protection on the source pool before a replacement, and its PDB protection expires after one hour.

1. Deploy the Helm budgets before a node pool replacement.
2. Enable GKE deletion protection on existing pools in a separate Terraform apply before hardware changes.
3. Verify sufficient replicas and replacement capacity.


## Brainstore Automation Writer pool

The Automation Writer pool (`brainstore.automationwriter`) is an optional,
dedicated Brainstore writer pool for the automations writer loop and the
queries needed for automation processing.
The writer nodes partition the loops through `BRAINSTORE_WRITER_LOOP_CONFIG`:

- Automation writer nodes run `BRAINSTORE_WRITER_LOOP_CONFIG=include:automations`.
- When `brainstore.automationwriter.replicas > 0`, the regular writer pool is
  automatically set to `BRAINSTORE_WRITER_LOOP_CONFIG=exclude:automations`.
- When the pool is disabled (`replicas: 0`, the default), no
  `BRAINSTORE_WRITER_LOOP_CONFIG` is set and the writer pool handles every
  writer loop, including automations — so existing deployments are unaffected.
- A null or missing `replicas` renders as 0. An empty replica count would
  otherwise make Kubernetes run 1 pod, so both pools would process automations.

With replicas above zero, the chart creates an internal Service.
`brainstore.automationwriter.service.port` (default 4000) controls the listener, container port, probes, Service port, and API URL.
The API receives
`BRAINSTORE_AUTOMATION_WRITER_URL` whenever the pool has replicas. A compatible
API release decides which queries use this endpoint. With no replicas, the URL
is omitted and the API falls back to the regular writers.
The API startup gate covers every rendered reader and writer role, including
automation writers and pools that are scaling down to zero.

The include/exclude split follows `brainstore.automationwriter.replicas` in the
Helm values. `kubectl scale` or an autoscaler changes the live pod count only;
it does not move automations between pools.

Ensure the pool and Service are ready before
deploying an API release that uses the endpoint. Coordinate API routing changes
before scaling the pool to zero: running API processes retain their endpoint
until restarted. The regular writers keep `exclude:automations` until their
rollout finishes, so automations pause until those new writer pods are Ready.
Turning the pool on briefly runs automations on both pools until the regular
writers roll.

The pool requires Brainstore `v2.16.0` or newer. That is the first image that
honors `BRAINSTORE_WRITER_LOOP_CONFIG`. When `brainstore.image.tag` is a release
tag (`vX.Y.Z`), setting `replicas` above 0 fails the render unless the tag is
`v2.16.0` or newer. Commit SHAs and other custom tags carry no version, so the
chart does not check them; make sure such an image includes `v2.16.0`.

`helm upgrade --reuse-values` does not add this pool's default values. If the
installed release has no `brainstore.automationwriter` map, the pool stays off.
`--set brainstore.automationwriter.replicas=1` on that upgrade still renders:
missing pool fields are filled from the chart defaults. Set
`brainstore.image.tag` to `v2.16.0` or newer in the same upgrade.

This option is not recommended for most deployments; enable it only with
guidance from Braintrust support.

## Testing

This Helm chart includes comprehensive automated unit tests.

```bash
# Run all tests
./test.sh
```

## Breaking Changes

### Version 2

With version 2 of this helm, the Brainstore pods are split into Readers and Writers improving performance and the ability to independently scale for more read operations or write operations. For existing customers that have deployed our Helm or via other means on Kubernetes, please update your override values file or deployment to match this change. This will result in no data loss, but will be a brief downtime as the existing Brainstore Pods are removed and new Brainstore Pods for Reading and Writing are launched.

### Version 3

Breaking change only for Azure customers which introduced the Azure Container Storage CSI driver.

### Version 4

This version of the Helm is in preparation of 2.0.0 of the Braintrust Self hosted Data Plane. Starting with 1.1.32 Brainstore will now need to reach out to the API, where before Brainstore didn't talk to the API. In Helm this is being done over the internal Kubernetes endpoint. If you have additional security restrictions or are limiting traffic between services, this will need to be allowed before upgrading to 2.0.0 of the data plane.

We are also increasing the default sizing of our deployments, please ensure you have the node pool capacity for these increased defaults.

### Version 5

This release adds new Brainstore Fast Readers and enables them by default. Fast readers are isolated Brainstore nodes that handle common and known safe queries that power the Braintrust UI. This effectively isolates resource intensive adhoc queries into the standard Brainstore readers nodes which helps to keep the UI responsive.
You may have to adjust your helm values.yaml overrides if you have adjusted any defaults for standard Brainstore reader nodes. We recommend keeping your fast readers sized the same as your existing readers and starting with only two nodes.

Also if you have custom readiness checks, please unset these customizations and use our new default readiness checks. There is a bug in the dataplane where the endpoint we were using for readiness checks, would never recover if it failed.

### Version 6

This version introduces opt-in no-PG mode, allowing Brainstore to store objects directly without PostgreSQL. The new `skipPgForBrainstoreObjects` value defaults to `""` (disabled), so upgrading makes no behavioral change unless you explicitly set it. This solves a longstanding bottleneck - the rate and volume of data ingestion is no longer limited by Postgres, and this means faster, more reliable data ingestion at higher scale.

> **WARNING: no-PG must only be enabled after upgrading to Data Plane 2.0 images.** A known bug on 1.1.32 was fixed in the 2.0 images. Do not enable no-PG on 1.1.32.

> **WARNING: This is a one-way operation.** Once an object type has been migrated off PostgreSQL, it cannot be un-migrated without downtime.

This version also adds first-class `brainstoreWalFooterVersion` support and auto-derived `BRAINSTORE_RESPONSE_CACHE_URI` / `BRAINSTORE_CODE_BUNDLE_URI` from existing `objectStorage` config.

## Example Values Files

Example values files for different cloud providers and configurations are located in the `examples/` folder.

- `examples/google-autopilot/values.yaml`: GKE Autopilot deployment.
- `examples/google-autopilot-cel/values.yaml`: GKE Autopilot deployment with CEL-friendly security settings.
- `examples/google-api-isolation-autoscaling/values.yaml`: Minimal example for API workload isolation and per-pool autoscaling on GKE (combine with an Autopilot or Standard values file).
- `examples/google-standard/values.yaml`: GKE Standard deployment.

## Release ordering

`deploymentOrdering.enabled` (default `true`) orders startup as migrations →
Brainstore → API pools, enabled AI Gateway, and enabled Loop Runtime. Only changed
workload pod templates roll out; unchanged workloads keep serving. A no-op Helm
upgrade creates no new migration Job or pod rollout.

**Upgrade:** `api.brainstoreStartupGate` is no longer read. Existing opt-outs must
set `deploymentOrdering.enabled: false`; the old `false` value does not disable
the new ordering.

Gateway has its own Kubernetes ServiceAccount regardless of ordering; configure
its name with `aiGateway.serviceAccount.name`.

Ordering gates container startup, not Kubernetes object updates. Gates read the
latest desired state from a stable ConfigMap and verify each Brainstore role's
expected pod-template identity, observed generation, and complete readiness.
Old Ready pods cannot satisfy a changed role's gate; unchanged healthy roles can.

`deploymentOrdering.timeoutSeconds` bounds each phase. Stable tags select the
newest API pool or Brainstore release, always in `api.image.repository`.
Automatic selection drops digests from other repositories. Override the selection
with `deploymentOrdering.migrationImageTag`, using a tag, `tag@digest`, or `@digest`.
Opaque API or Brainstore pins require both a stable `minimumVersion` compatibility
assertion and an explicit migration tag for a bundle containing all required migrations.
Known stable images still undergo version checks; opaque Brainstore pods must
match their Deployment's exact image and declared release. See [values.yaml](values.yaml).
Use `--wait --wait-for-jobs` with a sufficient Helm timeout.

Migration Jobs use `<release>-migrate-<content-hash>`, keyed by release identity,
image, and execution configuration. Successful Jobs and immutable configuration
snapshots are retained and reused, including on rollback. After diagnosing a failed
migration, delete its failed Job before
retrying the same inputs with Helm. Rollback does not reverse SQL changes;
migrations must remain backward-compatible. External Secret value changes and
replaced images behind unchanged tags are not detected; use immutable image pins
and explicitly restart affected workloads when changing external secrets.

The legacy startup-gate ConfigMap is preserved unchanged while old API replicas
may still need it; new pods use the stable ordering ConfigMap.

After uninstall, before reusing a release name, delete Jobs labeled
`braintrust.dev/migration-release=<release>` with foreground deletion and wait for
completion, then delete labeled ConfigMaps, Roles, and RoleBindings. Never delete
records still needed by active workloads or rollback revisions.
