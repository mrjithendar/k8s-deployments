{{/* The server_instructions in config.toml (configmap.yaml): what Claude and ChatGPT are told they may read. */}}
{{- define "k8s-mcp.instructions" -}}
Read-only access to the k3s cluster behind jithendar.com. Nothing can be changed through this server, and Secrets, ConfigMaps and RBAC objects are never readable.
{{- if .Values.readableNamespaces }} Pods, logs, events and workloads can be read only in these namespaces: {{ join ", " .Values.readableNamespaces }}. Use the namespaced tools (pods_list_in_namespace, resources_list with a namespace) for them; listing across all namespaces is refused. Nodes, namespaces, storage classes and persistent volumes can be read cluster-wide.
{{- end }}
{{- end -}}
