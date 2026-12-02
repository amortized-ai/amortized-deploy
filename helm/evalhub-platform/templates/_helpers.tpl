{{/* Labels on everything this release creates. */}}
{{- define "evalhub-platform.labels" -}}
app.kubernetes.io/name: evalhub-platform
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: amortized
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end -}}

{{/* The Secret with db-url the EvalHub resource points at. */}}
{{- define "evalhub-platform.dbSecret" -}}
{{- if .Values.evalhub.database.bundled -}}
evalhub-db
{{- else -}}
{{- required "evalhub.database.existingSecret is required when evalhub.database.bundled is false" .Values.evalhub.database.existingSecret -}}
{{- end -}}
{{- end -}}
