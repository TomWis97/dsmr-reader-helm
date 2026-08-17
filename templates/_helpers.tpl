{{/*
Chart name, truncated for use in resource names.
*/}}
{{- define "dsmr-reader.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Fully qualified app name.
*/}}
{{- define "dsmr-reader.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Common labels.
*/}}
{{- define "dsmr-reader.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "dsmr-reader.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Selector labels.
*/}}
{{- define "dsmr-reader.selectorLabels" -}}
app.kubernetes.io/name: {{ include "dsmr-reader.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Name of the Secret holding DJANGO_SECRET_KEY / DB password / admin password.
*/}}
{{- define "dsmr-reader.secretName" -}}
{{- .Values.secrets.existingSecret | default (include "dsmr-reader.fullname" .) -}}
{{- end -}}

{{/*
Name of the PVC/emptyDir used for /app/backups.
*/}}
{{- define "dsmr-reader.backupsClaimName" -}}
{{- .Values.persistence.backups.existingClaim | default (printf "%s-backups" (include "dsmr-reader.fullname" .)) -}}
{{- end -}}

{{/*
CSRF trusted origins: explicit value, else derived from the ingress hostname.
*/}}
{{- define "dsmr-reader.csrfTrustedOrigins" -}}
{{- if .Values.django.csrfTrustedOrigins -}}
{{- .Values.django.csrfTrustedOrigins -}}
{{- else if .Values.ingress.enabled -}}
{{- printf "https://%s" .Values.ingress.hostname -}}
{{- end -}}
{{- end -}}
