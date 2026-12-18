{{/* Refuses to render without the owner's numbers, the node or a published image, with a message that says what to set. */}}
{{- define "ubuntu-desktop.check" -}}
{{- if not .Values.image.digest }}
{{- fail "image.digest is empty: set it to the digest that the workflow \"Build Ubuntu desktop image\" printed when it pushed the tag in image.tag" }}
{{- end }}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" .Values.image.digest) }}
{{- fail "image.digest must be sha256:<64 hex digits>" }}
{{- end }}
{{- $resources := .Values.resources | default dict }}
{{- range $kind := list "requests" "limits" }}
{{- range $what := list "cpu" "memory" }}
{{- if not (dig $kind $what "" $resources) }}
{{- fail (printf "resources.%s.%s is not set: the owner chooses it (var.ubuntu_desktop in minikube-infrastructure/vars/contabo-k3s.tfvars)" $kind $what) }}
{{- end }}
{{- end }}
{{- end }}
{{- $priority := dig "value" nil (.Values.priorityClass | default dict) }}
{{- if or (kindIs "invalid" $priority) (typeIs "string" $priority) (typeIs "bool" $priority) }}
{{- fail "priorityClass.value is not set: the owner chooses it (var.ubuntu_desktop.priority)" }}
{{- end }}
{{- if ne (float64 $priority) (float64 (int64 $priority)) }}
{{- fail "priorityClass.value must be a whole number" }}
{{- end }}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" (toString .Values.node)) }}
{{- fail "node is not set: the Kubernetes name of the GUI node (var.ubuntu_desktop.node), so the desktop never runs elsewhere" }}
{{- end }}
{{- if not (kindIs "bool" .Values.rdp.clipboard) }}
{{- fail "rdp.clipboard must be true or false" }}
{{- end }}
{{- if not (kindIs "bool" (dig "install" nil (.Values.claudeCode | default dict))) }}
{{- fail "claudeCode.install must be true or false" }}
{{- end }}
{{- if not (kindIs "bool" (dig "remoteControl" nil (.Values.claudeCode | default dict))) }}
{{- fail "claudeCode.remoteControl must be true or false" }}
{{- end }}
{{- if not (kindIs "bool" (dig "reinstallAtStart" nil (.Values.tools | default dict))) }}
{{- fail "tools.reinstallAtStart must be true or false" }}
{{- end }}
{{- if not (kindIs "bool" (dig "disabled" false .Values.rdp)) }}
{{- fail "rdp.disabled must be true or false" }}
{{- end }}
{{- if and .Values.rdp.disabled .Values.rdp.allowedCidrs }}
{{- fail "rdp.disabled is true but rdp.allowedCidrs has entries: direct RDP is either off or open to a list" }}
{{- end }}
{{- range .Values.rdp.allowedCidrs }}
{{- if not (regexMatch "^([0-9]{1,3}\\.){3}[0-9]{1,3}/(1[6-9]|2[0-9]|3[0-2])$" .) }}
{{- fail (printf "rdp.allowedCidrs: %s is not an IPv4 network of /16 or narrower" .) }}
{{- end }}
{{- end }}
{{- range (.Values.egress.nodeAddresses | default list) }}
{{- if not (regexMatch "^([0-9]{1,3}\\.){3}[0-9]{1,3}/32$" (toString .)) }}
{{- fail (printf "egress.nodeAddresses: %v is not one IPv4 address written as a /32" .) }}
{{- end }}
{{- end }}
{{- end }}

{{- define "ubuntu-desktop.labels" -}}
app.kubernetes.io/name: ubuntu-desktop
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
