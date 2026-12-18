{{/*
Get the namespace to use for resources
*/}}
{{- define "braintrust.namespace" -}}
{{- if .Values.global.createNamespace -}}
{{- .Values.global.namespace -}}
{{- else -}}
{{- .Release.Namespace -}}
{{- end -}}
{{- end -}}

{{/*
Build backward-compatible Deployment rollout settings for one workload.
Template-level defaults are required because `helm upgrade --reuse-values` from
a chart version that predates these settings does not merge in new chart values.
*/}}
{{- define "braintrust.deploymentRollout.config" -}}
{{- $defaultStrategy := dict
  "type" "RollingUpdate"
  "rollingUpdate" (dict "maxSurge" "100%" "maxUnavailable" 0)
-}}
{{- $strategy := mergeOverwrite (deepCopy $defaultStrategy) (deepCopy (.config.strategy | default dict)) -}}
{{- $rollout := dict
  "minReadySeconds" (int (.config.minReadySeconds | default 0))
  "progressDeadlineSeconds" (int (.config.progressDeadlineSeconds | default 600))
  "strategy" $strategy
-}}
{{- toYaml $rollout -}}
{{- end -}}

{{/*
Validate Deployment rollout timing for one workload.
*/}}
{{- define "braintrust.deploymentRollout.validate" -}}
{{- $path := required "deployment rollout configuration path is required" .path -}}
{{- $minReadySeconds := int .config.minReadySeconds -}}
{{- $progressDeadlineSeconds := int .config.progressDeadlineSeconds -}}
{{- if le $progressDeadlineSeconds $minReadySeconds -}}
{{- fail (printf "%s.progressDeadlineSeconds (%d) must be greater than %s.minReadySeconds (%d)" $path $progressDeadlineSeconds $path $minReadySeconds) -}}
{{- end -}}
{{- end -}}

{{/*
Static fast reader query sources used by API.
*/}}
{{- define "braintrust.fastReaderQuerySourcesCsv" -}}
{{- $sources := list
  "summaryPaginatedObjectViewer [realtime]"
  "summaryPaginatedObjectViewer"
  "a602c972-1843-4ee1-b6bc-d3c1075cd7e7"
  "traceQueryFn-id"
  "traceQueryFn-rootSpanId"
  "fullSpanQueryFn-root_span_id"
  "fullSpanQueryFn-id"
-}}
{{- join "," $sources -}}
{{- end -}}

{{/*
Internal cluster URL for the API service.
*/}}
{{- define "braintrust.apiInternalUrl" -}}
http://{{ .Values.api.service.name | default .Values.api.name }}.{{ include "braintrust.namespace" . }}:{{ .Values.api.service.port }}
{{- end -}}

{{/*
Build one API pool from the shared api values plus pool-specific overrides.
Pool extraEnvVars are appended so shared provider configuration is retained.
*/}}
{{- define "braintrust.apiPoolConfig" -}}
{{- $base := deepCopy .root.Values.api -}}
{{- $_ := unset $base "workloadIsolation" -}}
{{- $overrides := deepCopy (.overrides | default dict) -}}
{{- $baseExtraEnvVars := get $base "extraEnvVars" | default (list) -}}
{{- $poolExtraEnvVars := get $overrides "extraEnvVars" | default (list) -}}
{{- $_ := unset $overrides "extraEnvVars" -}}
{{- $pool := mergeOverwrite $base $overrides -}}
{{- $_ := set $pool "extraEnvVars" (concat $baseExtraEnvVars $poolExtraEnvVars) -}}
{{- toYaml $pool -}}
{{- end -}}

{{/*
Return the API pools rendered by the chart. The default pool always exists;
ingest and background are added only when workload isolation is enabled.
*/}}
{{- define "braintrust.apiPools" -}}
{{- $default := include "braintrust.apiPoolConfig" (dict "root" . "overrides" (dict)) | fromYaml -}}
{{- $pools := list (dict "role" "default" "config" $default) -}}
{{- if .Values.api.workloadIsolation.enabled -}}
{{- $ingest := include "braintrust.apiPoolConfig" (dict "root" . "overrides" .Values.api.workloadIsolation.ingest) | fromYaml -}}
{{- $background := include "braintrust.apiPoolConfig" (dict "root" . "overrides" .Values.api.workloadIsolation.background) | fromYaml -}}
{{- $pools = append $pools (dict "role" "ingest" "config" $ingest) -}}
{{- $pools = append $pools (dict "role" "background" "config" $background) -}}
{{- end -}}
{{- toYaml $pools -}}
{{- end -}}

{{/*
Render the product-owned workload-isolation routes for an Istio VirtualService.
The static route contract is packaged with the chart at
files/contracts/api-workload-isolation-routes.yaml. User-supplied virtualService.http
routes are rendered after these routes as custom fallback behavior.
*/}}
{{- define "braintrust.apiWorkloadIsolationVirtualServiceRoutes" -}}
{{- $contract := .Files.Get "files/contracts/api-workload-isolation-routes.yaml" | fromYaml -}}
{{- $ingest := include "braintrust.apiPoolConfig" (dict "root" . "overrides" .Values.api.workloadIsolation.ingest) | fromYaml -}}
{{- $background := include "braintrust.apiPoolConfig" (dict "root" . "overrides" .Values.api.workloadIsolation.background) | fromYaml -}}
{{- $ingestDestination := dict "host" ($ingest.service.name | default $ingest.name) "port" (dict "number" $ingest.service.port) -}}
{{- $backgroundDestination := dict "host" ($background.service.name | default $background.name) "port" (dict "number" $background.service.port) -}}
{{- $routes := list -}}
{{- range $route := $contract.pools.ingest.routes -}}
{{- $match := dict "uri" (dict $route.pathType $route.path) -}}
{{- if $route.method -}}
{{- $_ := set $match "method" (dict "exact" $route.method) -}}
{{- end -}}
{{- $routes = append $routes (dict "match" (list $match) "route" (list (dict "destination" $ingestDestination))) -}}
{{- end -}}
{{- range $route := $contract.pools.background.routes -}}
{{- $match := dict "uri" (dict $route.pathType $route.path) -}}
{{- if $route.method -}}
{{- $_ := set $match "method" (dict "exact" $route.method) -}}
{{- end -}}
{{- $routes = append $routes (dict "match" (list $match) "route" (list (dict "destination" $backgroundDestination))) -}}
{{- end -}}
{{- toYaml $routes -}}
{{- end -}}

{{/*
Internal cluster URL Brainstore uses for function/scoring traffic. The
background pool is used only after workload isolation has been activated for
Brainstore, allowing existing deployments to stage a ready background pool.
*/}}
{{- define "braintrust.apiAiProxyInternalUrl" -}}
{{- if and .Values.api.workloadIsolation.enabled .Values.api.workloadIsolation.brainstoreAiProxyToBackground -}}
{{- $background := include "braintrust.apiPoolConfig" (dict "root" . "overrides" .Values.api.workloadIsolation.background) | fromYaml -}}
http://{{ $background.service.name | default $background.name }}:{{ $background.service.port }}
{{- else -}}
http://{{ .Values.api.service.name | default .Values.api.name }}:{{ .Values.api.service.port }}
{{- end -}}
{{- end -}}

{{/*
Internal cluster URL for the AI Gateway service.
*/}}
{{- define "braintrust.aiGatewayInternalUrl" -}}
http://{{ .Values.aiGateway.service.name | default .Values.aiGateway.name }}.{{ include "braintrust.namespace" . }}:{{ .Values.aiGateway.service.port }}
{{- end -}}

{{/* Also supports reused values that predate the Gateway ServiceAccount. */}}
{{- define "braintrust.aiGateway.serviceAccountName" -}}
{{- (.Values.aiGateway.serviceAccount | default dict).name | default "braintrust-ai-gateway" -}}
{{- end -}}

{{/*
Whether Loop Runtime is enabled. Values reused from a chart release that
predates Loop Runtime have no loopRuntime map, which means disabled.
*/}}
{{- define "braintrust.loopRuntime.enabled" -}}
{{- if (.Values.loopRuntime | default dict).enabled -}}true{{- end -}}
{{- end -}}

{{/* Validate the Loop Runtime configuration. */}}
{{- define "braintrust.loopRuntime.validate" -}}
{{- if include "braintrust.loopRuntime.enabled" . -}}
{{- $runtime := .Values.loopRuntime -}}
{{- $missingDefaults := "loopRuntime defaults are missing. Values reused from a chart release that predates Loop Runtime omit them; upgrade with --reset-then-reuse-values." -}}
{{- range $key := list "sandbox" "image" "service" "serviceAccount" "resources" "annotations" "labels" "podLabels" -}}
{{- if not (kindIs "map" (get $runtime $key)) -}}
{{- fail $missingDefaults -}}
{{- end -}}
{{- end -}}
{{- if ne .Values.cloud "google" -}}
{{- fail "loopRuntime.enabled requires cloud: google. On AWS, Loop Runtime runs on ECS through the Terraform module." -}}
{{- end -}}
{{- /* Reused values can provide each outer map while still omitting nested defaults. */ -}}
{{- range $value := list $runtime.name $runtime.image.pullPolicy $runtime.service.type $runtime.service.portName $runtime.serviceAccount.name -}}
{{- if or (not (kindIs "string" $value)) (eq (trim (toString $value)) "") -}}
{{- fail $missingDefaults -}}
{{- end -}}
{{- end -}}
{{- $sandbox := $runtime.sandbox -}}
{{- range $field := list "vcpuCount" "memoryMib" -}}
{{- if not (regexMatch "^0*[1-9][0-9]*$" (toString (index $sandbox $field))) -}}
{{- fail (printf "loopRuntime.sandbox.%s must be a positive integer" $field) -}}
{{- end -}}
{{- end -}}
{{- $secret := index $sandbox "clientTlsSecret" -}}
{{- if and (not (kindIs "invalid" $secret)) (not (kindIs "string" $secret)) -}}
{{- fail "loopRuntime.sandbox.clientTlsSecret must be a Secret Manager version reference or empty" -}}
{{- end -}}
{{- if and $secret (not (regexMatch "^projects/[A-Za-z0-9.:-]+/secrets/[A-Za-z0-9_-]+/versions/(latest|[0-9]+)$" $secret)) -}}
{{- fail "loopRuntime.sandbox.clientTlsSecret must be a Secret Manager version reference or empty" -}}
{{- end -}}
{{- $egress := $sandbox.egressGateway | default dict -}}
{{- $_ := required "objectStorage.google.brainstoreBucket is required" .Values.objectStorage.google.brainstoreBucket -}}
{{- $_ := required "objectStorage.google.apiBucket is required" .Values.objectStorage.google.apiBucket -}}
{{- range $path, $value := dict
  "loopRuntime.image.repository" $runtime.image.repository
  "loopRuntime.image.tag" ($runtime.image.tag | default "" | toString)
  "loopRuntime.serviceAccount.googleServiceAccount" $runtime.serviceAccount.googleServiceAccount
  "loopRuntime.sandbox.dnsUrl" $sandbox.dnsUrl
  "loopRuntime.sandbox.image" $sandbox.image
  "loopRuntime.sandbox.egressGateway.address" $egress.address
  "loopRuntime.sandbox.egressGateway.url" $egress.url
-}}
{{- if or (not (kindIs "string" $value)) (eq (trim (toString $value)) "") -}}
{{- fail (printf "%s is required" $path) -}}
{{- end -}}
{{- end -}}
{{- if not $egress.sourceRanges -}}
{{- fail "loopRuntime.sandbox.egressGateway.sourceRanges is required" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Autoscaling defaults also cover partial maps supplied with --reuse-values. */}}
{{- define "braintrust.loopRuntime.autoscaling" -}}
{{- $runtime := .Values.loopRuntime | default dict -}}
{{- $defaults := dict "enabled" false "minReplicas" 1 "maxReplicas" 50 "metricsPath" "/metrics" "targetConversationUtilization" "50" -}}
{{- $config := mergeOverwrite (deepCopy $defaults) (deepCopy ($runtime.autoscaling | default dict)) -}}
{{- range $key, $value := $defaults -}}
{{- if eq (index $config $key) nil -}}{{- $_ := set $config $key $value -}}{{- end -}}
{{- end -}}
{{- if and (include "braintrust.loopRuntime.enabled" .) $config.enabled -}}
{{- include "braintrust.loopRuntime.validate" . -}}
{{- if not (.Capabilities.APIVersions.Has "autoscaling.gke.io/v1beta1") -}}
{{- fail "loopRuntime.autoscaling requires the AutoscalingMetric API (autoscaling.gke.io/v1beta1). For helm template, pass --api-versions=autoscaling.gke.io/v1beta1." -}}
{{- end -}}
{{- if or (not (regexMatch "^[1-9][0-9]*$" (toString $config.minReplicas))) (not (regexMatch "^[1-9][0-9]*$" (toString $config.maxReplicas))) (lt (int $config.maxReplicas) (int $config.minReplicas)) -}}
{{- fail "loopRuntime.autoscaling requires positive minReplicas and maxReplicas >= minReplicas" -}}
{{- end -}}
{{- if not (and (gt (float64 $config.targetConversationUtilization) 0.0) (le (float64 $config.targetConversationUtilization) 100.0)) -}}
{{- fail "loopRuntime.autoscaling.targetConversationUtilization must be greater than 0 and at most 100" -}}
{{- end -}}
{{- if or (not (kindIs "string" $config.metricsPath)) (not (hasPrefix "/" (toString $config.metricsPath))) -}}
{{- fail "loopRuntime.autoscaling.metricsPath must be an absolute HTTP path" -}}
{{- end -}}
{{- toYaml $config -}}
{{- end -}}
{{- end -}}

{{/* Internal cluster URL for the Loop Runtime service. */}}
{{- define "braintrust.loopRuntimeInternalUrl" -}}
http://{{ .Values.loopRuntime.service.name | default .Values.loopRuntime.name }}.{{ include "braintrust.namespace" . }}:{{ .Values.loopRuntime.service.port }}
{{- end -}}

{{/* Product-owned Loop Runtime routes for an Istio VirtualService. */}}
{{- define "braintrust.loopRuntimeVirtualServiceRoutes" -}}
- match:
    - uri:
        exact: /loop/runtime
    - uri:
        prefix: /loop/runtime/
  route:
    - destination:
        host: {{ .Values.loopRuntime.service.name | default .Values.loopRuntime.name }}
        port:
          number: {{ .Values.loopRuntime.service.port }}
{{- end -}}

{{/*
Validate API autoscaling prerequisites (GKE + AutoscalingMetric CRD).
*/}}
{{- define "braintrust.apiAutoscaling.validate" -}}
{{- if ne .Values.cloud "google" }}
{{- fail "api.autoscaling is currently only supported when cloud is google (GKE)" }}
{{- end }}
{{- if not (.Capabilities.APIVersions.Has "autoscaling.gke.io/v1beta1") }}
{{- fail "api.autoscaling requires the AutoscalingMetric API (autoscaling.gke.io/v1beta1). Use GKE 1.35.1 or later, or verify with: kubectl api-resources | grep autoscalingmetric. For helm template without a cluster, pass --api-versions=autoscaling.gke.io/v1beta1." }}
{{- end }}
{{- end -}}

{{/*
Brainstore writer autoscaling defaults. Keep these equal to values.yaml.
The template applies them because `helm upgrade --reuse-values` from a chart
that predates writer autoscaling does not merge in new chart values.
*/}}
{{- define "braintrust.brainstoreWriter.autoscalingDefaults" -}}
enabled: false
minReplicas: 1
maxReplicas: 10
metricsPath: /metrics
compactionQueueSize:
  targetAverageValue: "15"
mergeLoopSegments:
  targetAverageValue: "400"
indexingPermitsUtilization:
  scaleUpAbove: "0.95"
  scaleDownBelow: "0.7"
behavior:
  scaleUp:
    stabilizationWindowSeconds: 180
    selectPolicy: Max
    policies:
      - type: Percent
        value: 25
        periodSeconds: 60
      - type: Pods
        value: 1
        periodSeconds: 60
  scaleDown:
    stabilizationWindowSeconds: 1800
    selectPolicy: Min
    policies:
      - type: Pods
        value: 1
        periodSeconds: 900
{{- end -}}

{{/*
The first Brainstore release that serves the writer autoscaling gauges.
TODO(INF-1002): placeholder. The gauges are not in 2.26.0. Set the real release
here and in README.md after the Brainstore change ships.
*/}}
{{- define "braintrust.brainstoreWriter.autoscalingMinimumVersion" -}}
2.27.0
{{- end -}}

{{/*
Resolved Brainstore writer autoscaling settings. Missing or null settings use
the defaults above. When enabled, the settings and prerequisites are validated.
*/}}
{{- define "braintrust.brainstoreWriter.autoscaling" -}}
{{- $defaults := include "braintrust.brainstoreWriter.autoscalingDefaults" . | fromYaml -}}
{{- $provided := (.Values.brainstore.writer | default dict).autoscaling | default dict -}}
{{- $config := dict -}}
{{- /* index, not get: get returns "" for a missing key, which hides the default. */ -}}
{{- range $key := list "enabled" "minReplicas" "maxReplicas" "metricsPath" -}}
{{- $value := index $provided $key -}}
{{- $_ := set $config $key (ternary (index $defaults $key) $value (kindIs "invalid" $value)) -}}
{{- end -}}
{{- /*
Merge behavior over the defaults, one direction and one field at a time.
--reuse-values from an older chart has no default behavior, so a partial
override must not drop the default policies. A policies list replaces the
default list. Not mergeOverwrite: it skips zero values such as 0 seconds.
*/ -}}
{{- $behavior := deepCopy $defaults.behavior -}}
{{- $providedBehavior := index $provided "behavior" -}}
{{- if kindIs "map" $providedBehavior -}}
{{- range $direction, $rules := $providedBehavior -}}
{{- $defaultRules := index $behavior $direction -}}
{{- if and (kindIs "map" $rules) (kindIs "map" $defaultRules) -}}
{{- range $field, $value := $rules -}}
{{- if not (kindIs "invalid" $value) -}}
{{- $_ := set $defaultRules $field $value -}}
{{- end -}}
{{- end -}}
{{- else if not (kindIs "invalid" $rules) -}}
{{- $_ := set $behavior $direction $rules -}}
{{- end -}}
{{- end -}}
{{- else if not (kindIs "invalid" $providedBehavior) -}}
{{- $behavior = $providedBehavior -}}
{{- end -}}
{{- $_ := set $config "behavior" $behavior -}}
{{- range $metric, $keys := dict "compactionQueueSize" (list "targetAverageValue") "mergeLoopSegments" (list "targetAverageValue") "indexingPermitsUtilization" (list "scaleUpAbove" "scaleDownBelow") -}}
{{- $section := index $provided $metric | default dict -}}
{{- if not (kindIs "map" $section) -}}
{{- fail (printf "brainstore.writer.autoscaling.%s must be a map" $metric) -}}
{{- end -}}
{{- $resolved := dict -}}
{{- range $key := $keys -}}
{{- $value := index $section $key -}}
{{- $_ := set $resolved $key (ternary (index $defaults $metric $key) $value (kindIs "invalid" $value)) -}}
{{- end -}}
{{- $_ := set $config $metric $resolved -}}
{{- end -}}
{{- if $config.enabled -}}
{{- if ne .Values.cloud "google" -}}
{{- fail "brainstore.writer.autoscaling is currently only supported when cloud is google (GKE)" -}}
{{- end -}}
{{- if not (.Capabilities.APIVersions.Has "autoscaling.gke.io/v1beta1") -}}
{{- fail "brainstore.writer.autoscaling requires the AutoscalingMetric API (autoscaling.gke.io/v1beta1) with Pod metrics. Use GKE 1.37.0-gke.3100000 or later (preview from 1.36.4-gke.1247000), or verify with: kubectl api-resources | grep autoscalingmetric. For helm template without a cluster, pass --api-versions=autoscaling.gke.io/v1beta1." -}}
{{- end -}}
{{- if or (not (regexMatch "^[1-9][0-9]*$" (toString $config.minReplicas))) (not (regexMatch "^[1-9][0-9]*$" (toString $config.maxReplicas))) (lt (int $config.maxReplicas) (int $config.minReplicas)) -}}
{{- fail "brainstore.writer.autoscaling requires positive integer minReplicas and maxReplicas >= minReplicas" -}}
{{- end -}}
{{- if or (not (kindIs "string" $config.metricsPath)) (not (hasPrefix "/" $config.metricsPath)) -}}
{{- fail "brainstore.writer.autoscaling.metricsPath must be an absolute HTTP path" -}}
{{- end -}}
{{- range $setting := list "compactionQueueSize.targetAverageValue" "mergeLoopSegments.targetAverageValue" "indexingPermitsUtilization.scaleUpAbove" "indexingPermitsUtilization.scaleDownBelow" -}}
{{- $parts := splitList "." $setting -}}
{{- $value := index $config (index $parts 0) (index $parts 1) | toString -}}
{{- if or (not (regexMatch "^([0-9]+\\.?[0-9]*|\\.[0-9]+)$" $value)) (le (float64 $value) 0.0) -}}
{{- fail (printf "brainstore.writer.autoscaling.%s must be a positive number" $setting) -}}
{{- end -}}
{{- end -}}
{{- $up := float64 (toString $config.indexingPermitsUtilization.scaleUpAbove) -}}
{{- $down := float64 (toString $config.indexingPermitsUtilization.scaleDownBelow) -}}
{{- /* Utilization never exceeds 1, so a scale-up threshold of 1 never adds a writer. */ -}}
{{- if or (ge $up 1.0) (ge $down $up) -}}
{{- fail "brainstore.writer.autoscaling.indexingPermitsUtilization requires 0 < scaleDownBelow < scaleUpAbove < 1" -}}
{{- end -}}
{{- if not (kindIs "map" $config.behavior) -}}
{{- fail "brainstore.writer.autoscaling.behavior must be a map" -}}
{{- end -}}
{{- /*
An HPA has one target for each metric, plus a tolerance for each direction.
It scales up when the average exceeds target x (1 + scaleUp.tolerance), and
scales down when it falls below target x (1 - scaleDown.tolerance). A target at
the midpoint of the two thresholds gives the same tolerance in both directions.
Values are whole milli-units so that the API server keeps them unchanged.
*/ -}}
{{- $target := divf (addf $up $down) 2.0 -}}
{{- $tolerance := divf (subf $up $down) (addf $up $down) -}}
{{- $_ := set $config.indexingPermitsUtilization "targetAverageValue" (printf "%dm" (int (round (mulf $target 1000.0) 0))) -}}
{{- $toleranceMilli := printf "%dm" (int (round (mulf $tolerance 1000.0) 0)) -}}
{{- $behavior := deepCopy $config.behavior -}}
{{- range $direction := list "scaleUp" "scaleDown" -}}
{{- $rules := index $behavior $direction | default dict -}}
{{- if not (kindIs "map" $rules) -}}
{{- fail (printf "brainstore.writer.autoscaling.behavior.%s must be a map" $direction) -}}
{{- end -}}
{{- if not (hasKey $rules "tolerance") -}}
{{- $_ := set $rules "tolerance" $toleranceMilli -}}
{{- end -}}
{{- $_ := set $behavior $direction $rules -}}
{{- end -}}
{{- $_ := set $config "behavior" $behavior -}}
{{- /* Only release tags carry a version. Commit SHAs and custom tags are the operator's responsibility. */ -}}
{{- $tag := first (splitList "@" (toString .Values.brainstore.image.tag)) -}}
{{- $minimum := include "braintrust.brainstoreWriter.autoscalingMinimumVersion" . -}}
{{- if and (regexMatch "^v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$" $tag) (not (semverCompare (printf ">=%s" $minimum) $tag)) -}}
{{- fail (printf "brainstore.writer.autoscaling requires brainstore image v%s or newer. brainstore.image.tag is %q, which does not serve the writer autoscaling metrics." $minimum $tag) -}}
{{- end -}}
{{- end -}}
{{- toYaml $config -}}
{{- end -}}

{{/*
Render Brainstore container resources with provider-specific ephemeral storage.

Google Autopilot keeps the legacy behavior of defaulting the ephemeral-storage
request to volume.size when no explicit total request is set. AWS EKS requires
an explicit total pod-local storage budget that includes cache, optional /tmp,
and normal writable-layer/log overhead.
*/}}
{{- define "braintrust.brainstoreResources" -}}
{{- $root := .root -}}
{{- $resources := deepCopy .resources -}}
{{- $supportsEphemeralStorage := or (eq $root.Values.cloud "aws") (and (eq $root.Values.cloud "google") (eq $root.Values.google.mode "autopilot")) -}}
{{- $request := "" -}}
{{- if and .ephemeralStorage .ephemeralStorage.request -}}
{{- $request = .ephemeralStorage.request -}}
{{- else if and (eq $root.Values.cloud "google") (eq $root.Values.google.mode "autopilot") .volumeSize -}}
{{- $request = .volumeSize -}}
{{- end -}}
{{- if and $supportsEphemeralStorage $request -}}
{{- $requests := deepCopy (default (dict) $resources.requests) -}}
{{- $_ := set $requests "ephemeral-storage" $request -}}
{{- $_ := set $resources "requests" $requests -}}
{{- end -}}
{{- if and $supportsEphemeralStorage .ephemeralStorage .ephemeralStorage.limit -}}
{{- $limits := deepCopy (default (dict) $resources.limits) -}}
{{- $_ := set $limits "ephemeral-storage" .ephemeralStorage.limit -}}
{{- $_ := set $resources "limits" $limits -}}
{{- end -}}
{{- toYaml $resources -}}
{{- end -}}

{{/* Merge pod annotations; content identity rejects stale Ready rollouts. */}}
{{- define "braintrust.brainstore.podAnnotations" -}}
{{- $root := .root -}}
{{- $annotations := dict "checksum/config" (include (printf "%s/brainstore-%s-configmap.yaml" $root.Template.BasePath .role) $root | sha256sum) -}}
{{- if eq $root.Values.cloud "google" -}}
{{- $_ := set $annotations "iam.gke.io/gcp-service-account" (required "brainstore.serviceAccount.googleServiceAccount is required when cloud is google" $root.Values.brainstore.serviceAccount.googleServiceAccount) -}}
{{- end -}}
{{- $annotations = mergeOverwrite $annotations (deepCopy (.config.annotations.pod | default dict)) -}}
{{- $ordering := include "braintrust.deploymentOrdering.config" $root | fromYaml -}}
{{- if $ordering.enabled -}}
{{- $_ := unset $annotations "braintrust.dev/pod-template" -}}
{{- $_ := set $annotations "braintrust.dev/brainstore-version" (include "braintrust.brainstoreStartupGate.brainstoreVersion" $root) -}}
{{- if not ($root.brainstoreFingerprint | default false) -}}
{{- $context := merge (dict "brainstoreFingerprint" true) $root -}}
{{- $deployment := include (printf "%s/brainstore-%s-deployment.yaml" $root.Template.BasePath .role) $context | fromYaml -}}
{{- $_ := set $annotations "braintrust.dev/pod-template" ($deployment.spec.template | toJson | sha256sum) -}}
{{- end -}}
{{- end }}{{/* ordering.enabled */}}
{{- toYaml $annotations -}}
{{- end -}}

{{/*
Defaults for the optional automation writer pool.

helm upgrade --reuse-values does not merge new chart defaults. Enabling the
pool with only --set brainstore.automationwriter.replicas=1 leaves every other
field unset. Keep this map aligned with brainstore.automationwriter in values.yaml.
*/}}
{{- define "braintrust.automationWriter.defaults" -}}
name: brainstore-automationwriter
labels: {}
podLabels: {}
annotations:
  configmap: {}
  deployment: {}
  service: {}
  pod: {}
replicas: 0
minReadySeconds: 0
progressDeadlineSeconds: 600
strategy:
  type: RollingUpdate
  rollingUpdate:
    maxSurge: "100%"
    maxUnavailable: 0
service:
  name: ""
  type: ClusterIP
  port: 4000
  portName: http
resources:
  requests:
    cpu: "32"
    memory: "128Gi"
  limits:
    cpu: "32"
    memory: "128Gi"
cacheDir: /mnt/tmp/brainstore
objectStoreCacheMemoryLimit: 1Gi
objectStoreCacheFileSize: 1000Gi
verbose: true
volume:
  size: ""
  sizeLimit: ""
ephemeralStorage:
  request: ""
  limit: ""
tmpVolume:
  enabled: false
  sizeLimit: ""
extraEnvVars: []
nodeSelector: {}
tolerations: []
affinity: {}
extraContainers: []
extraVolumes: []
{{- end -}}

{{/*
Replica count for the automation writer pool. Null and missing both mean 0.
An empty replicas field would make Kubernetes run 1 pod.
*/}}
{{- define "braintrust.automationWriter.replicas" -}}
{{- int ((dig "automationwriter" "replicas" 0 .Values.brainstore) | default 0) -}}
{{- end -}}

{{/*
Resolved automation writer config: chart defaults overlaid with user values.
A null replica count is 0. An empty replicas field would make Kubernetes run 1 pod.
*/}}
{{- define "braintrust.automationWriter.config" -}}
{{- include "braintrust.automationWriter.validate" . -}}
{{- $defaults := include "braintrust.automationWriter.defaults" . | fromYaml -}}
{{- $provided := deepCopy (.Values.brainstore.automationwriter | default dict) -}}
{{- $pool := mergeOverwrite (deepCopy $defaults) $provided -}}
{{- $_ := set $pool "replicas" (int (include "braintrust.automationWriter.replicas" .)) -}}
{{- toYaml $pool -}}
{{- end -}}

{{/*
BRAINSTORE_WRITER_LOOP_CONFIG is ignored before brainstore v2.16.0. Enabling
the pool on an older image adds writers that still run every writer loop.
Only stable release tags (vX.Y.Z) are checked. Commit SHAs and other custom
tags carry no version, so the operator is responsible for compatibility.
*/}}
{{- define "braintrust.automationWriter.validate" -}}
{{- $replicas := int (include "braintrust.automationWriter.replicas" .) -}}
{{- if gt $replicas 0 -}}
{{- $tag := .Values.brainstore.image.tag | toString -}}
{{- if regexMatch "^v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$" $tag -}}
{{- if not (semverCompare ">=2.16.0" $tag) -}}
{{- fail (printf "brainstore.automationwriter requires brainstore image v2.16.0 or newer. brainstore.image.tag is %q, which does not implement BRAINSTORE_WRITER_LOOP_CONFIG." $tag) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
