{{/*
Only helpers that remove real duplication live here: the resource-name prefix,
the labels every top-level object carries, and the env/init-container blocks
that five Rails containers share. Everything else is spelled out in its own
template so a reader sees the manifest, not a macro.
*/}}

{{- define "syrus.fullname" -}}
{{- .Values.fullnameOverride | default "syrus" -}}
{{- end -}}

{{/*
Top-level metadata labels. Pod template labels and selectors are deliberately
NOT these: selectors are immutable, and a template label change restarts every
pod, so they stay exactly what the workloads were created with.
*/}}
{{- define "syrus.labels" -}}
app: syrus
app.kubernetes.io/name: syrus
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "syrus.image" -}}
{{- required "image.tag (the commit SHA to run) is required" .Values.image.tag -}}
{{- end -}}

{{- define "syrus.databaseHost" -}}
{{- .Values.database.host | default (printf "%s-mysql" (include "syrus.fullname" .)) -}}
{{- end -}}

{{- define "syrus.secretEnv" -}}
- name: {{ .name }}
  valueFrom:
    secretKeyRef:
      key: {{ .key }}
      name: {{ .secret }}
{{- end -}}

{{/*
The environment every Rails process (web, db-prepare, workers, preview)
boots with. Order is kept stable so a render diffs cleanly.
*/}}
{{- define "syrus.railsEnv" -}}
{{- $s := .Values.secrets -}}
- name: TZ
  value: {{ .Values.timezone | quote }}
{{ include "syrus.secretEnv" (dict "name" "RAILS_MASTER_KEY" "secret" $s.rails "key" "master_key") }}
{{ include "syrus.secretEnv" (dict "name" "SECRET_KEY_BASE" "secret" $s.rails "key" "secret_key_base") }}
- name: DB_HOST
  value: {{ include "syrus.databaseHost" . | quote }}
{{ include "syrus.secretEnv" (dict "name" "SYRUS_DATABASE_PASSWORD" "secret" $s.mysql "key" "password") }}
- name: S3_BUCKET
  value: {{ .Values.s3.bucket | quote }}
- name: S3_ENDPOINT
  value: {{ .Values.s3.endpoint | quote }}
- name: S3_REGION
  value: {{ .Values.s3.region | quote }}
{{ include "syrus.secretEnv" (dict "name" "S3_ACCESS_KEY_ID" "secret" $s.s3 "key" "access_key_id") }}
{{ include "syrus.secretEnv" (dict "name" "S3_SECRET_ACCESS_KEY" "secret" $s.s3 "key" "secret_access_key") }}
- name: SCCACHE_BUCKET
  value: {{ .Values.sccache.bucket | quote }}
- name: SCCACHE_ENDPOINT
  value: {{ .Values.sccache.endpoint | quote }}
- name: SCCACHE_REGION
  value: {{ .Values.sccache.region | quote }}
- name: SCCACHE_S3_KEY_PREFIX
  value: {{ .Values.sccache.keyPrefix | quote }}
{{ include "syrus.secretEnv" (dict "name" "AWS_ACCESS_KEY_ID" "secret" $s.sccache "key" "access_key_id") }}
{{ include "syrus.secretEnv" (dict "name" "AWS_SECRET_ACCESS_KEY" "secret" $s.sccache "key" "secret_access_key") }}
- name: SYRUS_APP_HOST
  value: {{ required "app.host is required" .Values.app.host | quote }}
- name: SYRUS_PREVIEW_BASE_DOMAIN
  value: {{ .Values.app.previewBaseDomain | default .Values.app.host | quote }}
- name: SYRUS_GITHUB_REPO
  value: {{ .Values.app.githubRepo | quote }}
- name: SYRUS_BUG_REPORT_OWNER
  value: {{ .Values.app.bugReportOwner | quote }}
- name: SEARCH_DATABASE_PATH
  value: {{ printf "%s/search.sqlite3" .Values.search.mountPath | quote }}
- name: SYRUS_ROLLOUT_RESTART_TOKEN
  value: {{ .Values.app.rolloutRestartToken | quote }}
{{- if .Values.plugins.sync.enabled }}
- name: SYRUS_PLUGIN_SYNC_ENABLED
  value: "1"
- name: SYRUS_PLUGIN_MANIFEST_PUBLIC_KEY
  value: {{ required "plugins.sync.manifestPublicKey is required when plugins.sync.enabled" .Values.plugins.sync.manifestPublicKey | quote }}
{{- if .Values.plugins.sync.strict }}
- name: SYRUS_PLUGIN_SYNC_STRICT
  value: "1"
{{- end }}
{{- end }}
{{- end -}}

{{/*
Plugin configuration Secrets, exposed as environment variables on every Rails
process (the same five containers as syrus.railsEnv). Renders nothing, not an
empty envFrom, when none are configured.
*/}}
{{- define "syrus.railsEnvFrom" -}}
{{- with .Values.plugins.envFromSecrets }}
envFrom:
{{- range . }}
- secretRef:
    name: {{ . }}
{{- end }}
{{- end }}
{{- end -}}

{{/* What a worker-image process (home, compute, preview) adds. Takes (dict "ctx" $ "role" "worker"). */}}
{{- define "syrus.workerEnv" -}}
- name: HOME
  value: /syrus-home
- name: MISE_DATA_DIR
  value: /syrus-home/.local/share/mise
- name: HEALTHCHECK_FRESHNESS_SECONDS
  value: {{ .ctx.Values.workers.healthcheckFreshnessSeconds | quote }}
- name: SYRUS_ROLE
  value: {{ .role }}
- name: MY_POD_IP
  valueFrom:
    fieldRef:
      fieldPath: status.podIP
- name: SYRUS_TERMINAL_HOST
  valueFrom:
    fieldRef:
      fieldPath: status.podIP
{{- end -}}

{{- define "syrus.gitMirrorEnv" -}}
{{- if .Values.gitMirror.enabled }}
- name: SYRUS_PLUGIN_SERVICE_GIT_MIRROR_URL
  value: {{ printf "http://%s-git-mirror:8080" (include "syrus.fullname" .) }}
{{ include "syrus.secretEnv" (dict "name" "SYRUS_GIT_MIRROR_TOKEN" "secret" .Values.secrets.gitMirror "key" "token") }}
{{- end }}
{{- end -}}

{{- define "syrus.imagePullSecrets" -}}
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
{{- range . }}
- name: {{ . }}
{{- end }}
{{- end }}
{{- end -}}

{{- define "syrus.dnsConfig" -}}
{{- with .Values.dnsConfig }}
dnsConfig:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{/*
/syrus-home is a hostPath: make it writable by the rails user, then seed the
mise toolchain and the Lean toolchain the image ships so a fresh node does not
reinstall them. seed-lean only checks once a node's home has the toolchain.
*/}}
{{- define "syrus.workerInitContainers" -}}
initContainers:
- name: chown-home
  image: busybox:1.36
  command: ["sh", "-c", "chown 1000:1000 /syrus-home && chmod 0775 /syrus-home"]
  env:
  - name: TZ
    value: {{ .Values.timezone | quote }}
  securityContext:
    runAsUser: 0
  volumeMounts:
  - mountPath: /syrus-home
    name: worker-data
- name: seed-mise
  image: {{ printf "%s:%s" .Values.image.workerRepository (include "syrus.image" .) }}
  command: ["sh", "-c", "mkdir -p /syrus-home/.local/share/mise/installs && cp -rn /opt/mise/installs/. /syrus-home/.local/share/mise/installs/"]
  env:
  - name: TZ
    value: {{ .Values.timezone | quote }}
  volumeMounts:
  - mountPath: /syrus-home
    name: worker-data
- name: seed-lean
  image: {{ printf "%s:%s" .Values.image.workerRepository (include "syrus.image" .) }}
  command: ["/rails/bin/seed-lean-toolchain"]
  env:
  - name: TZ
    value: {{ .Values.timezone | quote }}
  - name: HOME
    value: /syrus-home
  volumeMounts:
  - mountPath: /syrus-home
    name: worker-data
{{- end -}}

{{- define "syrus.workerDataVolume" -}}
- name: worker-data
  hostPath:
    path: {{ .Values.workers.homeHostPath }}
    type: DirectoryOrCreate
{{- end -}}

{{/*
Worker wiring for container execution: the broker's socket on the node, the
token as a file (so processes started with a scrubbed environment can read
it), and the image graders run in.
*/}}
{{- define "syrus.containerExecutionEnv" -}}
{{- if .Values.containerExecution.enabled }}
- name: SYRUS_CONTAINER_EXECUTION_BROKER
  value: unix:/run/syrus-exec/broker.sock
- name: SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN_FILE
  value: /run/syrus-exec-token/token
- name: SYRUS_CONTAINER_EXECUTION_IMAGE
  value: {{ printf "%s:%s" .Values.image.workerRepository (include "syrus.image" .) }}
- name: SYRUS_CONTAINER_EXECUTION_READ_ONLY_PATHS
  value: {{ .Values.containerExecution.readOnlyPaths | quote }}
{{- end }}
{{- end -}}

{{- define "syrus.containerExecutionMounts" -}}
{{- if .Values.containerExecution.enabled }}
- mountPath: /run/syrus-exec
  name: exec-broker-socket
- mountPath: /run/syrus-exec-token
  name: exec-broker-token
  readOnly: true
{{- end }}
{{- end -}}

{{- define "syrus.containerExecutionVolumes" -}}
{{- if .Values.containerExecution.enabled }}
- name: exec-broker-socket
  hostPath:
    path: {{ .Values.containerExecution.socketHostPath }}
    type: DirectoryOrCreate
- name: exec-broker-token
  secret:
    secretName: {{ .Values.secrets.containerExecution }}
{{- end }}
{{- end -}}

{{/*
Worker container securityContext: workers.securityContext, plus the opt-in
workers.appArmorProfile when one is set. Left unset, the container keeps the
runtime's default AppArmor profile.
*/}}
{{- define "syrus.workerSecurityContext" -}}
{{- $context := deepCopy .Values.workers.securityContext -}}
{{- with .Values.workers.appArmorProfile -}}
{{- $_ := set $context "appArmorProfile" . -}}
{{- end -}}
{{- toYaml $context -}}
{{- end -}}
