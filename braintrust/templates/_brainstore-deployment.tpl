{{/*
Brainstore Deployment shared by every role: reader, writer, fastreader, and
automationwriter. Each brainstore-<role>-deployment.yaml file includes this
define, and other helpers render those files by name, so keep one file per role.

Parameters:
  root             - the chart root context
  role             - role name (reader, writer, fastreader, automationwriter)
  config           - the role's resolved values map
  probePort        - optional; overrides httpGet.port on both probes
  requireLocalDisk - when false, Azure Container Storage falls back to emptyDir
                     (defaults to true)
*/}}
{{- define "braintrust.brainstore.deployment" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $c := .config -}}
{{- $probePort := .probePort -}}
{{- $requireLocalDisk := ternary .requireLocalDisk true (hasKey . "requireLocalDisk") -}}
{{- $ordering := include "braintrust.deploymentOrdering.config" $root | fromYaml -}}
{{- $rollout := include "braintrust.deploymentRollout.config" (dict "config" $c) | fromYaml -}}
{{- include "braintrust.deploymentRollout.validate" (dict "path" (printf "brainstore.%s" $role) "config" $rollout) }}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ $c.name }}
  namespace: {{ include "braintrust.namespace" $root }}
  {{- with (merge (deepCopy $c.labels) $root.Values.global.labels) }}
  labels:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with $c.annotations.deployment }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
spec:
  replicas: {{ $c.replicas }}
  minReadySeconds: {{ $rollout.minReadySeconds }}
  progressDeadlineSeconds: {{ add (int $rollout.progressDeadlineSeconds) (ternary (int $ordering.timeoutSeconds) 0 $ordering.enabled) }}
  strategy:
    type: {{ $rollout.strategy.type }}
    {{- if eq $rollout.strategy.type "RollingUpdate" }}
    rollingUpdate:
      {{- toYaml $rollout.strategy.rollingUpdate | nindent 6 }}
    {{- end }}
  selector:
    matchLabels:
      app: {{ $c.name }}
  template:
    metadata:
      labels:
        app: {{ $c.name }}
        {{- if eq $root.Values.cloud "azure" }}
        azure.workload.identity/use: "true"
        {{- end }}
        {{- if eq $root.Values.cloud "google" }}
        gke-workload-identity/use: "true"
        {{- end }}
        {{- with (merge (deepCopy $c.podLabels) $c.labels $root.Values.global.labels) }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      annotations:
        {{- include "braintrust.brainstore.podAnnotations" (dict "root" $root "role" $role "config" $c) | nindent 8 }}
    spec:
      serviceAccountName: {{ $root.Values.brainstore.serviceAccount.name }}
      {{- with $c.podSecurityContext }}
      securityContext:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- if or $c.nodeSelector (and (eq $root.Values.cloud "google") (eq $root.Values.google.mode "autopilot")) }}
      nodeSelector:
        {{- with $c.nodeSelector }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
        {{- if and (eq $root.Values.cloud "google") (eq $root.Values.google.mode "autopilot") }}
        cloud.google.com/machine-family: {{ $root.Values.google.autopilotMachineFamily | default "c4" }}
        cloud.google.com/gke-ephemeral-storage-local-ssd: "true"
        cloud.google.com/compute-class: "Performance"
        {{- end }}
      {{- end }}
      {{- with $c.tolerations }}
      tolerations:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with $c.affinity }}
      affinity:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- if $ordering.enabled }}
      initContainers:
        {{- include "braintrust.migrations.initContainer" $root | nindent 8 }}
      {{- end }}
      containers:
        - name: brainstore-{{ $role }}
          image: "{{ $root.Values.brainstore.image.repository }}:{{ $root.Values.brainstore.image.tag }}"
          imagePullPolicy: {{ $root.Values.brainstore.image.pullPolicy }}
          {{- with $c.securityContext }}
          securityContext:
            {{- toYaml . | nindent 12 }}
          {{- end }}
          command: ["brainstore"]
          args: ["web"]
          ports:
            - containerPort: {{ $c.service.port }}
          resources:
            {{- include "braintrust.brainstoreResources" (dict
              "root" $root
              "resources" $c.resources
              "volumeSize" $c.volume.size
              "ephemeralStorage" $c.ephemeralStorage
            ) | nindent 12 }}
          {{- with $root.Values.brainstore.livenessProbe }}
          livenessProbe:
            {{- $probe := deepCopy . }}
            {{- if and $probePort $probe.httpGet }}
            {{- $_ := set $probe.httpGet "port" $probePort }}
            {{- end }}
            {{- toYaml $probe | nindent 12 }}
          {{- end }}
          {{- with $root.Values.brainstore.readinessProbe }}
          readinessProbe:
            {{- $probe := deepCopy . }}
            {{- if and $probePort $probe.httpGet }}
            {{- $_ := set $probe.httpGet "port" $probePort }}
            {{- end }}
            {{- toYaml $probe | nindent 12 }}
          {{- end }}
          envFrom:
            - configMapRef:
                name: {{ $c.name }}
          env:
            - name: BRAINSTORE_METADATA_URI
              valueFrom:
                secretKeyRef:
                  name: braintrust-secrets
                  key: PG_URL
            - name: BRAINSTORE_WAL_URI
              valueFrom:
                secretKeyRef:
                  name: braintrust-secrets
                  key: PG_URL
            - name: BRAINSTORE_REDIS_URI
              valueFrom:
                secretKeyRef:
                  name: braintrust-secrets
                  key: REDIS_URL
            - name: BRAINSTORE_XACT_MANAGER_URI
              valueFrom:
                secretKeyRef:
                  name: braintrust-secrets
                  key: REDIS_URL
            - name: BRAINSTORE_AI_PROXY_URL
              value: {{ include "braintrust.apiAiProxyInternalUrl" $root | quote }}
            {{- if eq $root.Values.brainstore.locksBackend "redis" }}
            - name: BRAINSTORE_LOCKS_URI
              valueFrom:
                secretKeyRef:
                  name: braintrust-secrets
                  key: REDIS_URL
            {{- end }}
            - name: BRAINSTORE_LICENSE_KEY
              valueFrom:
                secretKeyRef:
                  name: braintrust-secrets
                  key: BRAINSTORE_LICENSE_KEY
            - name: FUNCTION_SECRET_KEY
              valueFrom:
                secretKeyRef:
                  name: braintrust-secrets
                  key: FUNCTION_SECRET_KEY
            {{- if $c.extraEnvVars }}
            {{- toYaml $c.extraEnvVars | nindent 12 }}
            {{- end }}
          volumeMounts:
            - name: cache-volume
              mountPath: {{ $c.cacheDir }}
            {{- if $c.tmpVolume.enabled }}
            - name: tmp-volume
              mountPath: /tmp
            {{- end }}
            {{- if and (eq $root.Values.cloud "azure") $root.Values.azure.enableAzureKeyVaultDriver }}
            - name: secrets-store-inline
              mountPath: "/mnt/secrets-store"
              readOnly: true
            {{- end }}
      {{- with $c.extraContainers }}
      {{- toYaml . | nindent 8 }}
      {{- end }}
      volumes:
        {{- if $ordering.enabled }}
        {{- include "braintrust.migrations.volumes" $root | nindent 8 }}
        {{- end }}
        - name: cache-volume
          {{- if and (eq $root.Values.cloud "azure") $root.Values.azure.enableAzureContainerStorageDriver $requireLocalDisk }}
          ephemeral:
            volumeClaimTemplate:
              spec:
                volumeMode: Filesystem
                accessModes: ["ReadWriteOnce"]
                storageClassName: local
                resources:
                  requests:
                    storage: {{ required (printf "brainstore.%s.volume.size must be set" $role) (dig "volume" "size" "" $c) | quote }}
          {{- else }}
          emptyDir:
            {{- if $c.volume.sizeLimit }}
            sizeLimit: {{ $c.volume.sizeLimit | quote }}
            {{- else }}
            {}
            {{- end }}
          {{- end }}
        {{- if $c.tmpVolume.enabled }}
        - name: tmp-volume
          emptyDir:
            {{- if $c.tmpVolume.sizeLimit }}
            sizeLimit: {{ $c.tmpVolume.sizeLimit | quote }}
            {{- else }}
            {}
            {{- end }}
        {{- end }}
        {{- if and (eq $root.Values.cloud "azure") $root.Values.azure.enableAzureKeyVaultDriver }}
        - name: secrets-store-inline
          csi:
            driver: secrets-store.csi.k8s.io
            readOnly: true
            volumeAttributes:
              secretProviderClass: {{ $root.Values.azure.keyVaultName }}
        {{- end }}
        {{- with $c.extraVolumes }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
{{- end -}}
