{{- define "headscale.fullname" -}}
{{- if contains "headscale" .Release.Name -}}
{{- .Release.Name | trunc 50 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-headscale" (.Release.Name | trunc 40 | trimSuffix "-") -}}
{{- end -}}
{{- end -}}

{{- define "headscale.selector" -}}
app.kubernetes.io/name: headscale
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: server
{{- end -}}

{{- define "headscale.labels" -}}
{{ include "headscale.selector" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{- define "headscale.serverUrl" -}}
{{- .Values.serverUrl | default (printf "http://%s.%s.svc:8080" (include "headscale.fullname" .) .Release.Namespace) -}}
{{- end -}}

{{/* Pod-level sysctls, empty when there are none. */}}
{{- define "headscale.sysctls" -}}
{{- if eq .Values.deadPeer.method "podSysctl" }}
- name: net.ipv4.tcp_retries2
  value: {{ .Values.deadPeer.retries2 | int | quote }}
{{- end }}
{{- with .Values.tcpKeepalives }}
{{- if .enabled }}
- name: net.ipv4.tcp_keepalive_time
  value: {{ .time | int | quote }}
- name: net.ipv4.tcp_keepalive_intvl
  value: {{ .intvl | int | quote }}
- name: net.ipv4.tcp_keepalive_probes
  value: {{ .probes | int | quote }}
{{- end }}
{{- end }}
{{- end -}}
