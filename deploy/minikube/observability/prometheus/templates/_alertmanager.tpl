{{/* Alertmanager configuration, shared by alertmanager-config.yaml and the checksum in alertmanager-deployment.yaml. */}}
{{- define "alertmanager.config" -}}
route:
  receiver: site
  group_by: [alertname, severity]
  group_wait: {{ .Values.alertmanager.groupWait }}
  group_interval: {{ .Values.alertmanager.groupInterval }}
  repeat_interval: {{ .Values.alertmanager.repeatInterval }}
  routes:
    # Informational rules stay in Prometheus → Alerts only.
    - receiver: discard
      matchers: ['severity="info"']
    # Agent SLO alerts (moks-cms D-412, KAN-207): one notification per SLO and state change, plus the recovery notice.
    - receiver: site
      matchers: ['slo=~".+"']
      group_by: [alertname, slo]
    # Events the site's web worker already emails itself (moks-cms D-357, D-396): no second email.
    - receiver: discard
      matchers: ['delivered_by="web-worker"']
inhibit_rules:
  # A critical alert hides the warning with the same name (for example a hard and a soft threshold).
  - source_matchers: ['severity="critical"']
    target_matchers: ['severity="warning"']
    equal: [alertname]
receivers:
  - name: discard
  - name: site
    webhook_configs:
      - url: {{ .Values.alertmanager.webhook.url | quote }}
        send_resolved: true
        max_alerts: 50
        timeout: 10s
        http_config:
          authorization:
            type: Bearer
            credentials_file: /etc/alertmanager/webhook/token
{{- end }}
