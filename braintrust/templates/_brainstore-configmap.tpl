{{/*
Brainstore ConfigMap shared by every role: reader, writer, fastreader, and
automationwriter. Role-only keys (BRAINSTORE_WRITER_LOOP_CONFIG) stay in the
role files after the include. Pod checksum annotations hash each role file's
rendered text, so whitespace changes here restart every Brainstore pod.

Parameters:
  root       - the chart root context
  config     - the role's resolved values map
  readerOnly - BRAINSTORE_READER_ONLY_MODE
  webPort    - also set BRAINSTORE_WEB_PORT to the service port
*/}}
{{- define "braintrust.brainstore.configmap" -}}
{{- $root := .root -}}
{{- $c := .config -}}
{{- $readerOnly := .readerOnly | default false -}}
{{- $webPort := .webPort | default false -}}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ $c.name }}
  namespace: {{ include "braintrust.namespace" $root }}
  {{- with (merge (deepCopy $c.labels) $root.Values.global.labels) }}
  labels:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with $c.annotations.configmap }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
data:
  BRAINSTORE_READER_ONLY_MODE: {{ ternary "true" "false" $readerOnly | quote }}
  BRAINSTORE_VERBOSE: {{ (or (eq (toString $c.verbose) "true") (eq (toString $c.verbose) "1")) | ternary "1" "0" | quote }}
  BRAINSTORE_PORT: {{ $c.service.port | quote }}
  {{- if $webPort }}
  BRAINSTORE_WEB_PORT: {{ $c.service.port | quote }}
  {{- end }}
  BRAINSTORE_CACHE_DIR: {{ $c.cacheDir | quote }}
  BRAINSTORE_OBJECT_STORE_CACHE_MEMORY_LIMIT: {{ $c.objectStoreCacheMemoryLimit | quote }}
  BRAINSTORE_OBJECT_STORE_CACHE_FILE_SIZE: {{ $c.objectStoreCacheFileSize | quote }}
  {{- if eq $root.Values.cloud "azure" }}
  # See here for reference:
  # https://docs.rs/object_store/latest/object_store/azure/struct.MicrosoftAzureBuilder.html
  AZURE_STORAGE_ACCOUNT_NAME: {{ $root.Values.objectStorage.azure.storageAccountName | quote }}
  # This will create odd paths like az://brainstore/brainstore/index, but it maintains the naming and prefix conventions
  # with AWS and avoids confusion with env vars.
  BRAINSTORE_INDEX_URI: "az://{{ $root.Values.objectStorage.azure.brainstoreContainer }}/brainstore/index"
  BRAINSTORE_REALTIME_WAL_URI: "az://{{ $root.Values.objectStorage.azure.brainstoreContainer }}/brainstore/wal"
  {{- if eq $root.Values.brainstore.locksBackend "objectStorage" }}
  BRAINSTORE_LOCKS_URI: "az://{{ $root.Values.objectStorage.azure.brainstoreContainer }}/brainstore/locks"
  {{- end }}
  {{- if $root.Values.objectStorage.azure.responseContainer }}
  BRAINSTORE_RESPONSE_CACHE_URI: "az://{{ $root.Values.objectStorage.azure.responseContainer }}/brainstore-cache"
  {{- end }}
  {{- if $root.Values.objectStorage.azure.codeBundleContainer }}
  BRAINSTORE_CODE_BUNDLE_URI: "az://{{ $root.Values.objectStorage.azure.codeBundleContainer }}"
  {{- end }}
  {{- else if eq $root.Values.cloud "aws" }}
  BRAINSTORE_INDEX_URI: "s3://{{ $root.Values.objectStorage.aws.brainstoreBucket }}/brainstore/index"
  BRAINSTORE_REALTIME_WAL_URI: "s3://{{ $root.Values.objectStorage.aws.brainstoreBucket }}/brainstore/wal"
  {{- if eq $root.Values.brainstore.locksBackend "objectStorage" }}
  BRAINSTORE_LOCKS_URI: "s3://{{ $root.Values.objectStorage.aws.brainstoreBucket }}/brainstore/locks"
  {{- end }}
  {{- if $root.Values.objectStorage.aws.responseBucket }}
  BRAINSTORE_RESPONSE_CACHE_URI: "s3://{{ $root.Values.objectStorage.aws.responseBucket }}/brainstore-cache"
  {{- end }}
  {{- if $root.Values.objectStorage.aws.codeBundleBucket }}
  BRAINSTORE_CODE_BUNDLE_URI: "s3://{{ $root.Values.objectStorage.aws.codeBundleBucket }}"
  {{- end }}
  {{- else if eq $root.Values.cloud "google" }}
  BRAINSTORE_INDEX_URI: "gs://{{ $root.Values.objectStorage.google.brainstoreBucket }}/brainstore/index"
  BRAINSTORE_REALTIME_WAL_URI: "gs://{{ $root.Values.objectStorage.google.brainstoreBucket }}/brainstore/wal"
  {{- if eq $root.Values.brainstore.locksBackend "objectStorage" }}
  BRAINSTORE_LOCKS_URI: "gs://{{ $root.Values.objectStorage.google.brainstoreBucket }}/brainstore/locks"
  {{- end }}
  {{- if $root.Values.objectStorage.google.apiBucket }}
  BRAINSTORE_RESPONSE_CACHE_URI: "gs://{{ $root.Values.objectStorage.google.apiBucket }}/brainstore-cache"
  BRAINSTORE_CODE_BUNDLE_URI: "gs://{{ $root.Values.objectStorage.google.apiBucket }}"
  {{- end }}
  {{- end }}
  BRAINSTORE_CONTROL_PLANE_TELEMETRY: {{ $root.Values.global.controlPlaneTelemetry | quote }}
  NO_COLOR: "1"
  {{- if $root.Values.skipPgForBrainstoreObjects }}
  BRAINSTORE_ASYNC_SCORING_OBJECTS: {{ $root.Values.skipPgForBrainstoreObjects | quote }}
  BRAINSTORE_LOG_AUTOMATIONS_OBJECTS: {{ $root.Values.skipPgForBrainstoreObjects | quote }}
  {{- end }}
{{- end -}}
