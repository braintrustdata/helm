# Loop Runtime on GKE

With v4.0.0 or later, set `enable_loop_runtime = true` in the
[GCP data-plane module](https://github.com/braintrustdata/terraform-google-braintrust-data-plane#loop-runtime-infrastructure)
and apply infrastructure first. With a module that exports
`loop_runtime.helm_chart_version`, select the chart once using
`loop_runtime_options.helm_chart_version`. Workers run in an isolated cluster, and Loop Runtime
stays in the primary cluster with its existing Autopilot or Standard mode.

## Helm-managed primary release

Infrastructure installs workers, waits for readiness and persists separate server
and client CA bundles in Secret Manager for reuse. Pass its configuration after
your existing Helm values:

```sh
terraform output -raw loop_runtime_helm_values_yaml > loop-values.yaml
primary_chart_version=$(terraform output -json loop_runtime | yq -p=json -e '.helm_chart_version')
helm upgrade --install braintrust oci://public.ecr.aws/braintrust/helm/braintrust \
  --namespace braintrust --create-namespace --version "$primary_chart_version" \
  --reset-then-reuse-values --values <existing-values.yaml> \
  --values loop-values.yaml --wait
```

On infrastructure versions without the chart-version output, supply the chart
version that matches `loopRuntime.image.tag` in the generated overlay.

Use a chart supporting `loopRuntime.sandbox.clientTlsSecret`. The overlay supplies
the secret reference, runtime identity, worker version and connection settings.
At Pod startup, Workload Identity loads the client bundle into memory for a
read-only runtime mount. Deploy compatible API, Brainstore, and routed AI Gateway
versions first. For Standard GKE, retain your `loopRuntime.nodeSelector` override
for the services pool.

## Terraform-managed primary release

Set the primary Helm release version from the infrastructure's
`loop_runtime.helm_chart_version` output and append `loop_runtime_helm_values_yaml`
after your existing values. Apply infrastructure first, then update the Helm
release.

## Clusters managed by your platform

Call the [worker bootstrap module](https://github.com/braintrustdata/terraform-google-braintrust-data-plane/tree/main/modules/gke-loop-bootstrap)
from your existing Terraform with the worker cluster's DNS API endpoint and
networking/storage outputs. It installs workers and TLS without creating a cluster,
and returns `helm_values_yaml` for the same Helm command above; no manual worker
install, certificate copying or connection overlay is needed. Your platform still
owns cluster/network resources and cloud IAM; keep organization settings, node
placement and any Cloud SQL Proxy sidecar in your existing primary values.

## Custom worker installations

These optional steps are for installations managing the worker release and TLS
themselves. Platform-managed clusters can use the automatic bootstrap above.
Provision standalone workers with the GCP infrastructure module:

```hcl
gke_isolated_workers = {
  network_cidr     = "10.64.0.0/16" # must not overlap existing ranges
  authorized_cidrs = ["192.0.2.10/32"] # replace with operator and CI egress ranges
  discovery        = { dns_name = "sandbox.<deployment>.internal" }
}
```

`<...>` values below come from `terraform output gke_isolated_workers` and
`terraform output loop_runtime_service_account`.

Select a published primary Helm chart that includes `loopRuntime.sandboxServiceImage`.
Its release values carry the compatible worker chart, worker image, and guest image. Explicit values after
`--reset-then-reuse-values` replace retained settings.
The API must report `ff_version` 82 or newer, and the Rust gateway must support
`x-bt-provider-model-map`.
Deploy the gateway with `aiGateway.enabled=true` first and wait for it to become
ready before applying this example, which turns on `aiGateway.useGateway`.
The TypeScript API proxy alone cannot restore the provider model IDs sent by Codex.

For EU or custom control planes, set `aiGateway.braintrustAppUrl`; Loop Runtime
uses the same URL. To override it for Loop only, set `BRAINTRUST_APP_URL` in
`loopRuntime.extraEnvVars`.

1. Create the mTLS Secrets in both clusters:

   ```sh
   braintrust/examples/gke-loop-runtime/create-sandbox-tls.sh "<discovery.hostname>" <worker> <primary>
   ```

2. Read the release bundle from the selected primary chart, then install the
   workers. Set the discovery hostname in `sandbox-service.yaml` before rendering
   it. The checksum comes from the worker chart URL.

   ```sh
   primary_chart_version='<published chart version>'
   primary_chart='oci://public.ecr.aws/braintrust/helm/braintrust'
   helm show values "$primary_chart" --version "$primary_chart_version" > primary-defaults.yaml
   worker_chart_url=$(yq -er '.loopRuntime.sandboxServiceChart' primary-defaults.yaml)
   worker_chart="${worker_chart_url##*/}"
   worker_chart_path="${worker_chart_url%/*}"
   worker_chart_sha256="${worker_chart_path##*/}"
   yq -e '.image = load("primary-defaults.yaml").loopRuntime.sandboxServiceImage |
     .prewarmTemplates[0].image = load("primary-defaults.yaml").loopRuntime.sandbox.image |
     select(.image != null and .image != "" and
       .prewarmTemplates[0].image != null and .prewarmTemplates[0].image != "")' \
     braintrust/examples/gke-loop-runtime/sandbox-service.yaml > sandbox-worker-values.yaml

   curl -fsSL "$worker_chart_url" -o "$worker_chart" &&
     printf '%s  %s\n' "$worker_chart_sha256" "$worker_chart" | shasum -a 256 -c - &&
     helm --kube-context <worker> upgrade --install sandbox-service "./$worker_chart" \
       --namespace braintrust-sandbox --values sandbox-worker-values.yaml --wait
   ```

3. Install the same primary chart version with your GKE values and the Loop
   overlay from this directory. Pass the selected runtime tag and guest image
   last so retained overrides cannot put the runtime and workers on different
   releases. For Standard GKE, set `loopRuntime.nodeSelector`
   to `{"braintrust/workload": "services"}` to use the services pool.

   ```sh
   yq -e '{"loopRuntime": {
     "image": {"tag": .loopRuntime.image.tag},
     "sandbox": {"image": .loopRuntime.sandbox.image}
   }}' primary-defaults.yaml > sandbox-primary-images.yaml
   helm --kube-context <primary> upgrade --install braintrust "$primary_chart" \
     --version "$primary_chart_version" --namespace braintrust --reset-then-reuse-values \
     --values <your GKE values> --values braintrust/examples/gke-loop-runtime/values.yaml \
     --values sandbox-primary-images.yaml --wait
   ```

Worker `replicas` is a floor; the controller scales from demand and usable capacity
within `controller.maxReplicas` and the Terraform node-pool maximum. Reserve an
extra worker for upgrades; requests can return `CapacityExhausted` while scaling
or at those limits.

## Filesystem retention

The automatic infrastructure bootstrap enables filesystem retention and supplies
the checkpoint store. The following overlay steps apply only to custom worker
installations. Keep the worker chart, worker image and Loop Runtime compatible.

Apply the GCP checkpoint-storage update first, then copy
`gke_isolated_workers.checkpoint_store` into `sandbox-service-retention.yaml`.
Only worker nodes receive checkpoint-bucket access through their node identity.

Apply the overlay using the same published worker chart and image as above:

```sh
helm --kube-context <worker> upgrade --install sandbox-service "./$worker_chart" \
  --namespace braintrust-sandbox --values sandbox-worker-values.yaml \
  --values braintrust/examples/gke-loop-runtime/sandbox-service-retention.yaml --wait
```

With `--reuse-values`, explicitly set both retention values and a compatible image.
The controller owns scaling and draining; retain its eviction protections.

Upgrade replacements default to a 15-minute drain deadline; expiry can lose active
edits or local-only checkpoints. Change `SANDBOX_SERVICE_WORKER_DRAIN_TIMEOUT_SECONDS`
in `controller.env`, or use `0` to wait indefinitely. Ordinary scale-down has no
such deadline.

Workers still use local SSD/XFS. Checkpoints preserve files at completed idle sleep
or preserving drain, excluding running processes and later edits. Allow local disk
headroom for checkpoints and active sandboxes, and verify file recovery across
sleep, wake, and worker replacement before relying on it.

Keep the bucket, URI and encryption key stable while retained sandboxes exist.
Coordinate rollback before disabling retention. Infrastructure removal retains
the bucket; import the original storage before re-enabling workers. See the
[storage lifecycle](https://github.com/braintrustdata/terraform-google-braintrust-data-plane/blob/main/ISOLATED_WORKERS.md#storage-and-lifecycle).

Loop Runtime defaults to one pod. Rolling updates use `maxSurge: 1` and
`maxUnavailable: 0`, giving a 1 → 2 → 1 rollout. Increase `loopRuntime.replicas`
for more capacity or pod redundancy.
With `helm upgrade --reuse-values`, add `--set loopRuntime.replicas=1`
to replace a retained count of two.
The runtime defaults to 20 claimed conversations per pod, with 2 CPU and 8Gi of memory.
Set `loopRuntime.extraEnvVars` to override the claim limit, and size `loopRuntime.resources`
for your workload. The in-memory cache budget is 256Mi.
When upgrading with `--reuse-values`, explicitly set the CPU and memory requests and
limits to 2 CPU and 8Gi if the release retained the old 1 CPU and 2Gi defaults.

For conversation-based runtime autoscaling, set `loopRuntime.autoscaling.enabled: true`.
This uses the same GKE custom-metrics prerequisites as `api.autoscaling` and defaults
to 1–50 pods at 50% claimed conversation capacity, with a five-minute downscale window.
The application must expose the gauge `loop_runtime_claimed_conversation_utilization`
(0–100 percent) at `/metrics` on the runtime HTTP port. `metricsPath`, `minReplicas`,
`maxReplicas`, and `targetConversationUtilization` are configurable under `loopRuntime.autoscaling`.
An image without that endpoint or gauge cannot drive metric-based scaling; there is no image-version gate.
The HPA owns replicas while enabled; disabling it restores `loopRuntime.replicas`.
Enabling it on an existing Deployment can initially reset the count to one.
The HPA target also sets sandbox capacity headroom, with a 1% sandbox minimum.
HPA targets below 1% stay unchanged; disabled autoscaling keeps the sandbox target
at 50%. Worker and node-pool maximums still bound sandbox capacity.

Sandbox administration is disabled by default. Set `loopRuntime.enableSandboxAdmin: true`
to allow authorized sysadmins to inspect and terminate sandboxes.

To shut down, set the worker release to `replicas: 0`, wait for the workers to
drain, then disable `loopRuntime.enabled` and uninstall the worker release. Its
pre-delete hook refuses to uninstall until workers drain.
