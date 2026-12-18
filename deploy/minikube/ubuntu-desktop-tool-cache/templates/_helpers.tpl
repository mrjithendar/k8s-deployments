{{/* Refuses to render without the node or a pinned image, with a message that says what to set. */}}
{{- define "tool-cache.check" -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" (toString .Values.image.digest)) }}
{{- fail "image.digest must be sha256:<64 hex digits>" }}
{{- end }}
{{- if not (hasPrefix "ghcr.io/" (toString .Values.image.repository)) }}
{{- fail "image.repository must be on ghcr.io" }}
{{- end }}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" (toString .Values.node)) }}
{{- fail "node is not set: the Kubernetes name of the GUI node (var.ubuntu_desktop.node), so the cache never runs elsewhere" }}
{{- end }}
{{- if eq (toString .Values.node) "worker-3" }}
{{- fail "node must not be worker-3 (the owner's rule)" }}
{{- end }}
{{- range (.Values.egress.nodeAddresses | default list) }}
{{- if not (regexMatch "^([0-9]{1,3}\\.){3}[0-9]{1,3}/32$" (toString .)) }}
{{- fail (printf "egress.nodeAddresses: %v is not one IPv4 address written as a /32" .) }}
{{- end }}
{{- end }}
{{- end }}

{{- define "tool-cache.labels" -}}
app.kubernetes.io/name: {{ .Values.name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: ubuntu-desktop
{{- end }}

{{- define "tool-cache.selector" -}}
app.kubernetes.io/name: {{ .Values.name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
