{{/* Helpers, used with {{ include "openemr.xxx" . }}. */}}

{{/* Base name = release name ("helm install openemr ..." -> "openemr"). 63 chars max for K8s names. */}}
{{- define "openemr.fullname" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Labels the Deployment uses to find its pods and the Service to find endpoints. Never change after install
     (selector of a Deployment is immutable). */}}
{{- define "openemr.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/* Full set of labels for every object (selector labels + informative ones). */}}
{{- define "openemr.labels" -}}
{{ include "openemr.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}
