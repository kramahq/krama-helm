{{- define "krama.name" -}}krama{{- end -}}

{{- define "krama.fullname" -}}
{{- if .Values.fullnameOverride -}}{{ .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else if contains "krama" .Release.Name -}}{{ .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else -}}{{ printf "%s-krama" .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end -}}
{{- end -}}

{{- define "krama.labels" -}}
app.kubernetes.io/name: krama
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "krama.selectorLabels" -}}
app.kubernetes.io/name: krama
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "krama.serviceAccountName" -}}
{{- default (include "krama.fullname" .) .Values.serviceAccount.name -}}
{{- end -}}

{{/* The address sandbox pods dial: the Service of this release, unless the chart is told another. */}}
{{- define "krama.controlUrl" -}}
{{- if .Values.provisioner.controlUrl -}}{{ .Values.provisioner.controlUrl }}
{{- else -}}ws://{{ include "krama.fullname" . }}.{{ .Release.Namespace }}.svc:{{ .Values.service.port }}/api/v1/runners/connect
{{- end -}}
{{- end -}}

{{/* The ClusterRole bound inside each organisation namespace. */}}
{{- define "krama.sandboxRole" -}}{{ include "krama.clusterName" . }}-sandbox-manager{{- end -}}

{{/*
The start of every cluster-scoped name. The full name, as it always was, or with clusterScope.uniqueNames the namespace, a
dot and the full name. A namespace never holds a dot, so two releases can never make the same name.
*/}}
{{- define "krama.clusterName" -}}
{{- if .Values.clusterScope.uniqueNames }}{{ .Release.Namespace }}.{{ end }}{{ include "krama.fullname" . }}
{{- end -}}

{{/* A PriorityClass name: (dict "ctx" $ "name" "krama-sandbox-active"). */}}
{{- define "krama.priorityClassName" -}}
{{- .name }}{{ if .ctx.Values.clusterScope.uniqueNames }}.{{ include "krama.clusterName" .ctx }}{{ end }}
{{- end -}}

{{/* A map without its null keys, so `runAsUser: null` leaves the field out wherever the null comes from. */}}
{{- define "krama.compact" -}}
{{- $out := dict -}}
{{- range $k, $v := . }}{{ if not (kindIs "invalid" $v) }}{{ $_ := set $out $k $v }}{{ end }}{{ end -}}
{{- toYaml $out -}}
{{- end -}}

{{/*
A file the server reads at start: (dict "ctx" $ "what" "identity"). "secret" or "configMap" (which kind of volume to mount),
or nothing when the file is not set. Naming it twice is refused.
*/}}
{{- define "krama.configKind" -}}
{{- $c := index .ctx.Values.config .what -}}
{{- $set := list -}}
{{- if $c.inline }}{{ $set = append $set (ternary "secret" "configMap" (eq .what "identity")) }}{{ end -}}
{{- if $c.existingSecret }}{{ $set = append $set "secret" }}{{ end -}}
{{- if $c.existingConfigMap }}{{ $set = append $set "configMap" }}{{ end -}}
{{- if gt (len $set) 1 }}{{ fail (printf "config.%s: set only one of inline, existingSecret and existingConfigMap" .what) }}{{ end -}}
{{- first (append $set "") -}}
{{- end -}}

{{/* The name of the Secret or ConfigMap behind it, and the key in it. */}}
{{- define "krama.configName" -}}
{{- $c := index .ctx.Values.config .what -}}
{{- coalesce $c.existingSecret $c.existingConfigMap (printf "%s-%s" (include "krama.fullname" .ctx) .what) -}}
{{- end -}}
{{- define "krama.configKey" -}}
{{- $c := index .ctx.Values.config .what -}}
{{- if $c.inline }}{{ .what }}.json{{ else }}{{ $c.key }}{{ end -}}
{{- end -}}

{{/* Inline content as JSON: a map written in values, or text (from --set-file), which must be JSON. */}}
{{- define "krama.configJson" -}}
{{- $v := index .ctx.Values.config .what "inline" -}}
{{- if kindIs "string" $v }}{{ $v = mustFromJson $v }}{{ end -}}
{{- if not (kindIs "map" $v) }}{{ fail (printf "config.%s.inline must be a JSON object" .what) }}{{ end -}}
{{- mustToPrettyJson $v -}}
{{- end -}}

{{/* The port of an http(s) address. */}}
{{- define "krama.urlPort" -}}
{{- $u := urlParse . -}}
{{- $port := regexFind ":[0-9]+$" $u.host | trimPrefix ":" -}}
{{- if $port }}{{ $port }}{{ else if eq $u.scheme "http" }}80{{ else }}443{{ end -}}
{{- end -}}

{{- define "krama.serviceAccountUser" -}}system:serviceaccount:{{ .Release.Namespace }}:{{ include "krama.serviceAccountName" . }}{{- end -}}

{{/* {a: b, c: d} as "a=b,c=d". */}}
{{- define "krama.pairs" -}}
{{- $out := list -}}
{{- range $k, $v := . }}{{ $out = append $out (printf "%s=%s" $k $v) }}{{ end -}}
{{- join "," $out -}}
{{- end -}}
