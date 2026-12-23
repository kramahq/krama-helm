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
{{- define "krama.sandboxRole" -}}{{ include "krama.fullname" . }}-sandbox-manager{{- end -}}

{{- define "krama.serviceAccountUser" -}}system:serviceaccount:{{ .Release.Namespace }}:{{ include "krama.serviceAccountName" . }}{{- end -}}

{{/* {a: b, c: d} as "a=b,c=d". */}}
{{- define "krama.pairs" -}}
{{- $out := list -}}
{{- range $k, $v := . }}{{ $out = append $out (printf "%s=%s" $k $v) }}{{ end -}}
{{- join "," $out -}}
{{- end -}}
