{{/* Nome do chart (lowercase, truncado em 63) */}}
{{- define "go-api.name" -}}
{{- default (lower .Chart.Name) .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "go-api.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Labels comuns (recomendadas pelo k8s + compat com selector legado app:) */}}
{{- define "go-api.labels" -}}
{{ include "go-api.selectorLabels" . }}
helm.sh/chart: {{ include "go-api.chart" . }}
app.kubernetes.io/name: {{ include "go-api.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ default .Chart.AppVersion .Values.image.tag | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* selectorLabels: ESTÁVEL (não inclui version). Usa "app:" como selector legado. */}}
{{- define "go-api.selectorLabels" -}}
app: {{ include "go-api.name" . }}
{{- end }}

{{- define "go-api.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "go-api.name" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/* Imagem: exige repository; usa tag (CI injeta) com fallback p/ appVersion. NUNCA latest. */}}
{{- define "go-api.image" -}}
{{- $repo := required "image.repository é obrigatório" .Values.image.repository -}}
{{- printf "%s:%s" $repo (default .Chart.AppVersion .Values.image.tag) -}}
{{- end }}
