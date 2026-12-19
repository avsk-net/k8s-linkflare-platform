{{- define "linkflare.labels" -}}
app.kubernetes.io/name: linkflare
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
{{- define "linkflare.selector" -}}
app.kubernetes.io/name: linkflare
app.kubernetes.io/component: api
{{- end }}
{{- define "linkflare.pgName" -}}{{ .Release.Name }}-pg{{- end }}
