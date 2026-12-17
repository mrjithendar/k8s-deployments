# Mock providers only: no cluster is contacted. Run: terraform init -backend=false && terraform test
mock_provider "helm" {}
mock_provider "kubernetes" {
  # The gateway's logins (scripts/istio/gateway-basic-auth.py writes them on mk4).
  override_data {
    target = data.kubernetes_secret_v1.gateway_basic_auth
    values = {
      data = {
        "prometheus-remote-write" = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "prometheus"              = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "loki-push"               = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "loki-read"               = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "redis"                   = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "docling"                 = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
      }
    }
  }
}
mock_provider "random" {}
mock_provider "time" {}

# Every run: the access charts refuse to plan without an allowlist (runs below override these to test that).
variables {
  postgres_allowed_ips = ["192.0.2.1/32"]
  redis_allowed_ips    = ["192.0.2.1/32"]
  # The runners' GitHub App (runners.tf).
  github_runners_app_id              = "1"
  github_runners_app_installation_id = "2"
  github_runners_app_private_key     = "-----BEGIN RSA PRIVATE KEY-----"
}

run "pinned_releases" {
  command = plan

  assert {
    condition = (
      alltrue([for r in helm_release.metrics_server : r.version == "3.14.0"]) &&
      helm_release.cert_manager.version == "v1.20.4" &&
      helm_release.istio_base.version == helm_release.istiod.version &&
      helm_release.istiod.version == "1.30.7" &&
      helm_release.istio_cni.version == helm_release.istiod.version &&
      helm_release.istio_ingressgateway.version == helm_release.istiod.version &&
      helm_release.kiali.version == "2.34.0" &&
      helm_release.grafana.version == "14.0.1"
    )
    error_message = "Chart versions are pinned; istio-base, istio-cni, istiod and the ingress gateway must stay on one version."
  }

  assert {
    condition = (
      alltrue([for r in helm_release.metrics_server : r.namespace == "kube-system"]) &&
      helm_release.cert_manager.namespace == "cert-manager" &&
      helm_release.letsencrypt.namespace == "cert-manager" &&
      helm_release.istiod.namespace == "istio-system" &&
      helm_release.istio_cni.namespace == "istio-system" &&
      helm_release.istio_ingressgateway.namespace == "istio-ingress" &&
      helm_release.istio_edge.namespace == helm_release.istio_ingressgateway.namespace &&
      helm_release.istio_mesh.namespace == "istio-system" &&
      helm_release.kiali.namespace == "istio-system" &&
      helm_release.prometheus.namespace == "monitoring" &&
      helm_release.grafana.namespace == "monitoring" &&
      helm_release.loki.namespace == "monitoring" &&
      helm_release.otel_collector.namespace == "observability" &&
      helm_release.jaeger[0].namespace == "observability"
    )
    error_message = "Release namespaces must match the live installations."
  }

  assert {
    condition = alltrue([for r in concat(helm_release.metrics_server, [
      helm_release.cert_manager, helm_release.prometheus, helm_release.grafana,
      helm_release.loki, helm_release.otel_collector, helm_release.jaeger[0],
    ]) : r.take_ownership])
    error_message = "These objects were applied by Argo CD without a Helm release; the first apply must adopt them."
  }

  assert {
    condition     = random_password.kiali_signing_key.length == 32 && !random_password.kiali_signing_key.special
    error_message = "Kiali signing keys must be 16, 24 or 32 characters."
  }
}

run "postgres_releases" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
  }

  assert {
    condition = (
      helm_release.cnpg_operator.version == "0.29.1" &&
      helm_release.cnpg_barman_cloud.version == "0.9.0" &&
      helm_release.cnpg_barman_cloud.namespace == helm_release.cnpg_operator.namespace &&
      helm_release.postgres_cluster.version == "0.9.0" &&
      helm_release.cnpg_operator.namespace == "cnpg-system" &&
      helm_release.postgres_cluster.namespace == "postgres-db" &&
      helm_release.postgres_access.namespace == helm_release.postgres_cluster.namespace &&
      helm_release.local_path_provisioner.namespace == "local-path-storage"
    )
    error_message = "CloudNativePG chart versions are pinned; the cluster and its access chart share namespace postgres-db."
  }
}

run "postgres_without_allowlist_fails" {
  command = plan

  variables {
    postgres_allowed_ips = []
  }

  expect_failures = [helm_release.postgres_access]
}

run "postgres_tenants_get_a_database_role_and_credentials" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    postgres_databases = {
      shop = { namespace = "shop-ns" }
      blog = { namespace = "blog-ns", connection_limit = 10, extensions = ["vector"] }
      ml   = { namespace = "blog-ns", secret_name = "postgres-ml-credentials" }
    }
  }

  assert {
    condition = (
      kubernetes_secret_v1.postgres_role["shop"].metadata[0].namespace == "postgres-db" &&
      kubernetes_secret_v1.postgres_role["shop"].metadata[0].name == "db-shop" &&
      kubernetes_secret_v1.postgres_role["shop"].type == "kubernetes.io/basic-auth" &&
      kubernetes_secret_v1.postgres_app["blog"].metadata[0].namespace == "blog-ns" &&
      kubernetes_secret_v1.postgres_app["blog"].metadata[0].name == "postgres-db-credentials" &&
      kubernetes_secret_v1.postgres_app["blog"].data.host == "postgres-cluster-pooler-rw.postgres-db.svc.cluster.local" &&
      kubernetes_secret_v1.postgres_app["blog"].data.dbname == "blog"
    )
    error_message = "Each application gets db-<name> in postgres-db and postgres-db-credentials (through PgBouncer) in its namespace."
  }

  assert {
    condition = (
      kubernetes_secret_v1.postgres_app["ml"].metadata[0].namespace == "blog-ns" &&
      kubernetes_secret_v1.postgres_app["ml"].metadata[0].name == "postgres-ml-credentials" &&
      kubernetes_secret_v1.postgres_app["ml"].data.dbname == "ml"
    )
    error_message = "A second database in a namespace writes its connection Secret under its own secret_name."
  }

  assert {
    condition = (
      [for r in local.postgres_tenants.cluster.roles : r.connectionLimit if r.name == "blog"][0] == 10 &&
      [for r in local.postgres_tenants.cluster.roles : r.connectionLimit if r.name == "shop"][0] == 50 &&
      alltrue([for d in local.postgres_tenants.databases : d.owner == d.name && d.databaseReclaimPolicy == "retain"])
    )
    error_message = "Each database is owned by its own role and kept when its entry is removed."
  }

  assert {
    condition = (
      [for d in local.postgres_tenants.databases : d.extensions if d.name == "blog"][0] == [{ name = "vector", ensure = "present" }] &&
      length([for d in local.postgres_tenants.databases : d.extensions if d.name == "shop"][0]) == 0
    )
    error_message = "A database lists the extensions the operator installs, and one without any lists none."
  }
}

run "postgres_tenants_cannot_share_a_connection_secret" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    postgres_databases = {
      first  = { namespace = "same-ns" }
      second = { namespace = "same-ns" }
    }
  }

  expect_failures = [var.postgres_databases]
}

run "postgres_reserved_names_refused" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    postgres_databases   = { postgres = { namespace = "x" } }
  }

  expect_failures = [var.postgres_databases]
}

run "redis_releases" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    redis_allowed_ips    = ["192.0.2.1/32"]
  }

  assert {
    condition = (
      helm_release.redis.version == "0.25.16" &&
      helm_release.redis.repository == "oci://registry-1.docker.io/cloudpirates" &&
      helm_release.redis.namespace == "redis" &&
      helm_release.redis_access.namespace == helm_release.redis.namespace &&
      kubernetes_namespace_v1.redis.metadata[0].labels["istio-injection"] == "enabled"
    )
    error_message = "The Valkey chart is pinned; it and its access chart share namespace redis, which is in the mesh."
  }
}

# The run's variables win over -var-file, so both CI passes (mk4 and Contabo variables) test each count.
run "redis_two_pods" {
  command = plan

  variables {
    redis_replicas = 2
  }

  assert {
    condition = (
      yamldecode(helm_release.redis.values[2]).replicaCount == 2 &&
      yamldecode(helm_release.redis.values[2]).sentinel.quorum == 2
    )
    error_message = "2 Valkey pods (mk4): Sentinel quorum 2 of 2."
  }
}

run "redis_three_pods" {
  command = plan

  variables {
    redis_replicas = 3
  }

  assert {
    condition = (
      yamldecode(helm_release.redis.values[2]).replicaCount == 3 &&
      yamldecode(helm_release.redis.values[2]).sentinel.quorum == 2
    )
    error_message = "3 Valkey pods (contabo-k3s): Sentinel quorum 2 of 3, so a lost worker still leaves a majority."
  }
}

run "redis_needs_a_replica" {
  command = plan

  variables {
    redis_replicas = 1
  }

  expect_failures = [var.redis_replicas]
}

run "keda_release" {
  command = plan

  assert {
    condition = (
      helm_release.keda.version == "2.21.1" &&
      helm_release.keda.repository == "https://kedacore.github.io/charts" &&
      helm_release.keda.namespace == "keda" &&
      kubernetes_namespace_v1.keda.metadata[0].labels["istio-injection"] == "enabled" &&
      kubernetes_namespace_v1.keda.metadata[0].labels["pod-security.kubernetes.io/enforce"] == "baseline"
    )
    error_message = "KEDA is pinned and runs in namespace keda, in the mesh, Pod Security baseline."
  }

  assert {
    condition = (
      yamldecode(helm_release.keda.values[0]).podLabels.metricsAdapter["sidecar.istio.io/inject"] == "false" &&
      yamldecode(helm_release.keda.values[0]).podLabels.webhooks["sidecar.istio.io/inject"] == "false" &&
      !can(yamldecode(helm_release.keda.values[0]).podLabels.keda["sidecar.istio.io/inject"])
    )
    error_message = "Only the operator gets a sidecar: the API server calls the metrics API server and the webhooks directly."
  }

  assert {
    condition = (
      yamldecode(helm_release.keda.values[0]).extraObjects[0].kind == "PeerAuthentication" &&
      yamldecode(helm_release.keda.values[0]).extraObjects[0].spec.selector.matchLabels.app == "keda-operator" &&
      yamldecode(helm_release.keda.values[0]).extraObjects[0].spec.mtls.mode == "STRICT" &&
      yamldecode(helm_release.keda.values[0]).extraObjects[0].spec.portLevelMtls["9666"].mode == "PERMISSIVE" &&
      length(yamldecode(helm_release.keda.values[0]).extraObjects[0].spec.portLevelMtls) == 1
    )
    error_message = "The operator stays STRICT except its gRPC port 9666, which the unmeshed metrics API server calls."
  }

  assert {
    condition     = contains(yamldecode(file("${local.minikube}/istio/mesh/values.yaml")).authorization.namespaces.monitoring, "keda")
    error_message = "KEDA's operator is an allowed caller of monitoring (its Prometheus scaler)."
  }
}

run "redis_without_allowlist_fails" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    redis_allowed_ips    = []
  }

  expect_failures = [helm_release.redis_access]
}

run "redis_tenants_get_a_scoped_user_and_credentials" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    redis_allowed_ips    = ["192.0.2.1/32"]
    redis_tenants = {
      shop = { namespace = "shop-ns", databases = [3] }
      blog = { namespace = "blog-ns", databases = [4, 5] }
    }
  }

  assert {
    condition = (
      kubernetes_secret_v1.redis_app["blog"].metadata[0].namespace == "blog-ns" &&
      kubernetes_secret_v1.redis_app["blog"].metadata[0].name == "redis-blog-credentials" &&
      kubernetes_secret_v1.redis_app["blog"].data.host == "valkey-master.redis.svc.cluster.local" &&
      kubernetes_secret_v1.redis_app["blog"].data.db == "4" &&
      kubernetes_secret_v1.redis_app["blog"].data.databases == "4,5"
    )
    error_message = "Each tenant gets redis-<name>-credentials in its namespace, pointing at the master proxy and its first database."
  }

  assert {
    condition = (
      local.redis_tenant_acl["blog"] == "~* &* +@all -@admin -flushall -swapdb db=4,5" &&
      local.redis_tenant_acl["shop"] == "~* &* +@all -@admin -flushall -swapdb db=3" &&
      length(local.redis_acl_lines) == 4 &&
      length(local.redis_overrides.config.extraConfig) == length(local.redis_values.config.extraConfig) + 4
    )
    error_message = "Each tenant's user is limited to its own databases and has no admin command; the file's config lines are kept."
  }
}

run "redis_shared_database_refused" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    redis_allowed_ips    = ["192.0.2.1/32"]
    redis_tenants = {
      a = { namespace = "x", databases = [1] }
      b = { namespace = "y", databases = [1, 2] }
    }
  }

  expect_failures = [var.redis_tenants]
}

run "argocd_uses_the_shared_valkey" {
  command = plan

  assert {
    condition = (
      helm_release.argocd.version == "10.10.5" &&
      helm_release.argocd.namespace == "argocd" &&
      kubernetes_namespace_v1.argocd.metadata[0].labels["istio-injection"] == "enabled" &&
      local.argocd_values.redis.enabled == false &&
      local.argocd_values["redis-ha"].enabled == false &&
      local.argocd_values.externalRedis.host == local.redis_host &&
      kubernetes_secret_v1.argocd_redis.metadata[0].namespace == "argocd" &&
      kubernetes_secret_v1.argocd_redis.data["redis-username"] == "argocd"
    )
    error_message = "Argo CD runs no Redis of its own; it signs in to valkey-master as ACL user argocd, from the mesh."
  }

  assert {
    condition = (
      local.redis_tenant_acl["argocd"] == "~* &* +@all -@admin -flushall -swapdb db=7" &&
      local.argocd_values.configs.params["redis.db"] == "7" &&
      contains(yamldecode(helm_release.redis_access.values[1]).clientNamespaces, "argocd") &&
      !contains(keys(kubernetes_secret_v1.redis_app), "argocd")
    )
    error_message = "ACL user argocd is limited to database 7 and namespace argocd may reach Valkey."
  }
}

run "redis_argocd_database_refused" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    redis_allowed_ips    = ["192.0.2.1/32"]
    redis_tenants        = { app = { namespace = "x", databases = [7] } }
  }

  expect_failures = [var.redis_tenants]
}

run "redis_reserved_name_refused" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    redis_allowed_ips    = ["192.0.2.1/32"]
    redis_tenants        = { default = { namespace = "x", databases = [1] } }
  }

  expect_failures = [var.redis_tenants]
}

run "redis_argocd_name_refused" {
  command = plan

  variables {
    postgres_allowed_ips = ["192.0.2.1/32"]
    redis_allowed_ips    = ["192.0.2.1/32"]
    redis_tenants        = { argocd = { namespace = "x", databases = [1] } }
  }

  expect_failures = [var.redis_tenants]
}

run "gatekeeper_releases" {
  command = plan

  assert {
    condition = (
      helm_release.gatekeeper.version == "3.23.1" &&
      helm_release.gatekeeper.namespace == "gatekeeper-system" &&
      helm_release.gatekeeper_library.namespace == "gatekeeper-system" &&
      helm_release.gatekeeper_constraints.namespace == "gatekeeper-system"
    )
    error_message = "Gatekeeper is pinned and its releases live in gatekeeper-system."
  }

  assert {
    condition     = time_sleep.gatekeeper_constraint_kinds.create_duration == "30s"
    error_message = "Constraints wait for Gatekeeper to create their kinds after the templates."
  }
}

run "github_runners" {
  command = plan
  # mk4's name, also when the suite runs with vars/contabo-k3s.tfvars.
  variables {
    runners_scale_set = "mk4"
  }

  assert {
    condition = (
      helm_release.arc_controller.version == "0.15.1" &&
      helm_release.arc_runners.version == helm_release.arc_controller.version &&
      helm_release.arc_controller.namespace == "runners-system" &&
      helm_release.arc_runners.namespace == "runners" &&
      kubernetes_secret_v1.runners_github_app.metadata[0].namespace == helm_release.arc_runners.namespace &&
      kubernetes_network_policy_v1.runners.metadata[0].namespace == helm_release.arc_runners.namespace
    )
    error_message = "ARC is pinned, both charts on one version; the controller and the runners have their own namespaces, the app's Secret and the NetworkPolicy sit with the runners."
  }

  assert {
    condition = (
      yamldecode(helm_release.arc_runners.values[1]).githubConfigUrl == "https://github.com/mrjithendar" &&
      yamldecode(helm_release.arc_runners.values[1]).githubConfigSecret == "github-app" &&
      yamldecode(helm_release.arc_runners.values[1]).runnerScaleSetName == "mk4" &&
      yamldecode(helm_release.arc_runners.values[1]).controllerServiceAccount.namespace == "runners-system" &&
      yamldecode(helm_release.arc_runners.values[1]).controllerServiceAccount.name == "arc-gha-rs-controller"
    )
    error_message = "Scale set mk4 registers for the organization mrjithendar with Secret github-app and the controller's ServiceAccount."
  }

  assert {
    condition = (
      can(regex("^ghcr\\.io/mrjithendar/mk4-runner:[0-9.]+-[0-9a-f]{12}$", yamldecode(helm_release.arc_runners.values[0]).template.spec.containers[0].image)) &&
      yamldecode(helm_release.arc_runners.values[0]).template.spec.initContainers[0].image == yamldecode(helm_release.arc_runners.values[0]).template.spec.containers[0].image &&
      !can(yamldecode(helm_release.arc_runners.values[0]).containerMode)
    )
    error_message = "Runners use the organization's pinned runner image (build-runner-image.yml), init container included; the dind layout is written out, not containerMode (whose docker:dind is unpinned)."
  }

  assert {
    condition = (
      can(regex("^docker:[0-9.]+-dind$", yamldecode(helm_release.arc_runners.values[0]).template.spec.initContainers[1].image)) &&
      yamldecode(helm_release.arc_runners.values[0]).template.spec.initContainers[1].securityContext.privileged &&
      yamldecode(helm_release.arc_runners.values[0]).template.spec.initContainers[1].restartPolicy == "Always" &&
      kubernetes_namespace_v1.runners.metadata[0].labels["pod-security.kubernetes.io/enforce"] == "privileged" &&
      kubernetes_namespace_v1.runners_system.metadata[0].labels["pod-security.kubernetes.io/enforce"] == "baseline" &&
      contains(yamldecode(file("${local.minikube}/gatekeeper/constraints/values.yaml")).privilegedContainers.excludedNamespaces, "runners")
    )
    error_message = "Each runner pod has a pinned, privileged dind sidecar; only namespace runners admits it (Pod Security privileged, Gatekeeper exclusion), the controller's namespace stays baseline."
  }

  assert {
    condition = (
      kubernetes_network_policy_v1.runners.spec[0].policy_types == tolist(["Ingress", "Egress"]) &&
      length(kubernetes_network_policy_v1.runners.spec[0].ingress) == 0 &&
      contains(kubernetes_network_policy_v1.runners.spec[0].egress[1].to[0].ip_block[0].except, "10.0.0.0/8") &&
      contains(kubernetes_network_policy_v1.runners.spec[0].egress[1].to[0].ip_block[0].except, "169.254.0.0/16")
    )
    error_message = "Runner pods accept no connections and reach public addresses only (not mk4's networks or the metadata service)."
  }
}

run "github_runners_without_app_fails" {
  command = plan

  variables {
    github_runners_app_private_key = ""
  }

  expect_failures = [kubernetes_secret_v1.runners_github_app]
}

run "github_runners_bad_config_url_fails" {
  command = plan

  variables {
    github_runners_config_url = "github.com/mrjithendar"
  }

  expect_failures = [var.github_runners_config_url]
}

# Dashboards from mrjithendar/monitoring: ConfigMaps in grafana-dashboards, which its deploy workflow may write and
# Grafana's sidecar may read; nobody gets more.
run "grafana_dashboards_namespace" {
  command = plan

  assert {
    condition = (
      kubernetes_namespace_v1.grafana_dashboards.metadata[0].name == "grafana-dashboards" &&
      toset(kubernetes_role_v1.grafana_dashboards_reader.rule[0].resources) == toset(["configmaps"]) &&
      toset(kubernetes_role_v1.grafana_dashboards_reader.rule[0].verbs) == toset(["get", "list", "watch"]) &&
      kubernetes_role_binding_v1.grafana_dashboards_reader.subject[0].name == "grafana" &&
      kubernetes_role_binding_v1.grafana_dashboards_reader.subject[0].namespace == "monitoring"
    )
    error_message = "Grafana's sidecar reads ConfigMaps in grafana-dashboards only."
  }

  assert {
    condition = (
      length(kubernetes_role_v1.dashboards_deployer.rule) == 1 &&
      toset(kubernetes_role_v1.dashboards_deployer.rule[0].api_groups) == toset([""]) &&
      toset(kubernetes_role_v1.dashboards_deployer.rule[0].resources) == toset(["configmaps"]) &&
      !kubernetes_service_account_v1.dashboards_deployer.automount_service_account_token &&
      kubernetes_role_binding_v1.dashboards_deployer.metadata[0].namespace == "grafana-dashboards"
    )
    error_message = "monitoring's deploy workflow manages ConfigMaps in grafana-dashboards, nothing else."
  }
}

# Read-only Grafana for everyone (grafana.tf, docs/grafana-public.md). Off: login only, every dashboard in the main
# org, nothing public on the gateway.
run "grafana_private_by_default" {
  command = plan

  variables {
    grafana_public = null
  }

  assert {
    condition = (
      length(helm_release.grafana.values) == 1 &&
      length(yamldecode(helm_release.istio_edge.values[1]).cloudflare.public) == 0
    )
    error_message = "Without grafana_public Grafana keeps its login and the gateway has no public path."
  }
}

run "grafana_public" {
  command = plan

  variables {
    cloudflare_proxied = true
    grafana_public     = { org_id = 2 }
  }

  assert {
    condition = (
      yamldecode(helm_release.grafana.values[1])["grafana.ini"]["auth.anonymous"].enabled &&
      yamldecode(helm_release.grafana.values[1])["grafana.ini"]["auth.anonymous"].org_name == "Public" &&
      yamldecode(helm_release.grafana.values[1])["grafana.ini"]["auth.anonymous"].org_role == "Viewer"
    )
    error_message = "Anonymous visitors are Viewers of the org \"Public\"."
  }

  assert {
    # Prometheus and Loki, no Jaeger: only the private dashboards read traces. Loki without links into Jaeger.
    condition = (
      [for ds in yamldecode(helm_release.grafana.values[1]).datasources["datasources-public.yaml"].datasources : "${ds.type}/${ds.uid}/${ds.orgId}"] == ["prometheus/roboshop-prometheus/2", "loki/roboshop-loki/2"] &&
      [for ds in yamldecode(helm_release.grafana.values[1]).datasources["datasources-public.yaml"].datasources : ds if ds.type == "loki"][0].jsonData.derivedFields == []
    )
    error_message = "The org \"Public\" gets Prometheus and Loki (without Jaeger links), nothing else."
  }

  assert {
    condition = (
      { for p in yamldecode(helm_release.grafana.values[1]).dashboardProviders["dashboardproviders.yaml"].providers : p.name => p.orgId } == { public = 2, private = 1 } &&
      !contains(keys(yamldecode(helm_release.grafana.values[1]).datasources), "datasources.yaml")
    )
    error_message = "Dashboards from public/ go to the org \"Public\", private/ stay in the main org; the main org's data sources are untouched."
  }

  assert {
    condition     = yamldecode(helm_release.istio_edge.values[1]).cloudflare.public == ["/grafana"]
    error_message = "The gateway serves /grafana only through Cloudflare."
  }

  assert {
    # Grafana's sidecar (inbound, Grafana's port) adds the reload script to Grafana's page.
    condition = (
      [for o in yamldecode(helm_release.grafana.values[1]).extraObjects : "${o.kind}/${o.metadata.name}"] == ["EnvoyFilter/grafana-cloudflare-challenge-reload"] &&
      yamldecode(helm_release.grafana.values[1]).extraObjects[0].spec.workloadSelector.labels == { "app.kubernetes.io/name" = "grafana", "app.kubernetes.io/instance" = "grafana" } &&
      yamldecode(helm_release.grafana.values[1]).extraObjects[0].spec.configPatches[0].match.context == "SIDECAR_INBOUND" &&
      yamldecode(helm_release.grafana.values[1]).extraObjects[0].spec.configPatches[0].match.listener.portNumber == 3000 &&
      strcontains(yamldecode(helm_release.grafana.values[1]).extraObjects[0].spec.configPatches[0].patch.value.typed_config.default_source_code.inline_string, "cf-mitigated")
    )
    error_message = "While Grafana is public, its sidecar reloads the page when Cloudflare's check runs out (cloudflare-challenge-reload.lua)."
  }
}

run "grafana_public_needs_cloudflare" {
  command = plan

  variables {
    cloudflare_proxied = false
    grafana_public     = { org_id = 2 }
  }

  expect_failures = [helm_release.grafana]
}

run "grafana_public_never_the_main_org" {
  command = plan

  variables {
    grafana_public = { org_id = 1 }
  }

  expect_failures = [var.grafana_public]
}

# Traces: Jaeger until var.tempo is set, then Tempo on R2 in its place (tempo.tf).
run "traces_stay_on_jaeger_without_tempo" {
  command = plan

  variables {
    grafana_public = null
  }

  assert {
    condition = (
      length(helm_release.jaeger) == 1 &&
      length(helm_release.tempo) == 0 &&
      length(data.kubernetes_secret_v1.tempo_r2) == 0 &&
      yamldecode(helm_release.otel_collector.values[1]).tracesEndpoint == "http://jaeger:4318"
    )
    error_message = "Without var.tempo Jaeger stays, the collector sends to it, and no R2 Secret is needed."
  }

  assert {
    # grafana_public is unset here: only values.yaml, whose Jaeger data source stays.
    condition     = length(helm_release.grafana.values) == 1
    error_message = "Without var.tempo Grafana keeps values.yaml's data sources (Jaeger)."
  }
}

run "tempo_replaces_jaeger" {
  command = plan

  variables {
    grafana_public = null
    tempo = {
      account_id = "0123456789abcdef0123456789abcdef"
      bucket     = "jithendar-traces"
      retention  = "720h"
    }
  }

  override_data {
    target = data.kubernetes_secret_v1.tempo_r2
    values = {
      data = {
        AWS_ACCESS_KEY_ID     = "k"
        AWS_SECRET_ACCESS_KEY = "s"
      }
    }
  }

  assert {
    condition = (
      length(helm_release.jaeger) == 0 &&
      helm_release.tempo[0].repository == "https://grafana-community.github.io/helm-charts" &&
      helm_release.tempo[0].chart == "tempo" &&
      helm_release.tempo[0].version == "3.2.1" &&
      helm_release.tempo[0].namespace == helm_release.otel_collector.namespace &&
      yamldecode(helm_release.otel_collector.values[1]).tracesEndpoint == "http://tempo:4318"
    )
    error_message = "With var.tempo Tempo (pinned chart) replaces Jaeger in observability, and the collector sends to it."
  }

  assert {
    condition = (
      yamldecode(helm_release.tempo[0].values[1]).tempo.retention == "720h" &&
      yamldecode(helm_release.tempo[0].values[1]).tempo.storage.trace.s3.bucket == "jithendar-traces" &&
      yamldecode(helm_release.tempo[0].values[1]).tempo.storage.trace.s3.endpoint == "0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com" &&
      yamldecode(helm_release.tempo[0].values[0]).tempo.storage.trace.backend == "s3" &&
      yamldecode(helm_release.tempo[0].values[0]).tempo.storage.trace.s3.part_size >= 5242880 &&
      yamldecode(helm_release.tempo[0].values[0]).tempo.extraEnvFrom == [{ secretRef = { name = "tempo-r2" } }] &&
      alltrue([for v in helm_release.tempo[0].values : length(setintersection(keys(yamldecode(v).tempo.storage.trace.s3), ["access_key", "secret_key"])) == 0])
    )
    error_message = "Tempo writes to the R2 bucket with equal multipart parts (R2 needs them), keeps blocks for the retention, and takes its keys from Secret tempo-r2, never from its values."
  }

  assert {
    condition = (
      [for ds in yamldecode(helm_release.grafana.values[1]).datasources["datasources.yaml"].datasources : "${ds.type}/${ds.uid}"] == ["prometheus/roboshop-prometheus", "loki/roboshop-loki", "tempo/tempo"] &&
      yamldecode(helm_release.grafana.values[1]).datasources["datasources.yaml"].deleteDatasources == [{ name = "Jaeger", orgId = 1 }] &&
      [for f in [for ds in yamldecode(helm_release.grafana.values[1]).datasources["datasources.yaml"].datasources : ds if ds.type == "loki"][0].jsonData.derivedFields : f.datasourceUid] == ["tempo"]
    )
    error_message = "Grafana's main org gets Tempo in place of Jaeger (deleted from its database), and Loki's trace links open Tempo."
  }
}

run "tempo_with_public_grafana" {
  command = plan

  variables {
    cloudflare_proxied = true
    grafana_public     = { org_id = 2 }
    tempo = {
      account_id = "0123456789abcdef0123456789abcdef"
      bucket     = "jithendar-traces"
      retention  = "720h"
    }
  }

  override_data {
    target = data.kubernetes_secret_v1.tempo_r2
    values = {
      data = {
        AWS_ACCESS_KEY_ID     = "k"
        AWS_SECRET_ACCESS_KEY = "s"
      }
    }
  }

  assert {
    # The public org's document stays second and never gets traces; Tempo's comes last.
    condition = (
      length(helm_release.grafana.values) == 3 &&
      [for ds in yamldecode(helm_release.grafana.values[1]).datasources["datasources-public.yaml"].datasources : ds.type] == ["prometheus", "loki"] &&
      contains([for ds in yamldecode(helm_release.grafana.values[2]).datasources["datasources.yaml"].datasources : ds.type], "tempo")
    )
    error_message = "With grafana_public and tempo, the org \"Public\" still gets only Prometheus and Loki."
  }
}

run "tempo_needs_its_r2_secret" {
  command = plan

  variables {
    tempo = {
      account_id = "0123456789abcdef0123456789abcdef"
      bucket     = "jithendar-traces"
      retention  = "720h"
    }
  }

  # The provider returns an empty Secret when it does not exist.
  override_data {
    target = data.kubernetes_secret_v1.tempo_r2
    values = {
      data = {}
    }
  }

  expect_failures = [data.kubernetes_secret_v1.tempo_r2]
}

run "tempo_retention_is_a_positive_duration" {
  command = plan

  variables {
    tempo = {
      account_id = "0123456789abcdef0123456789abcdef"
      bucket     = "jithendar-traces"
      retention  = "0h"
    }
  }

  expect_failures = [var.tempo]
}

run "tempo_retention_has_no_days" {
  command = plan

  variables {
    tempo = {
      account_id = "0123456789abcdef0123456789abcdef"
      bucket     = "jithendar-traces"
      retention  = "30d"
    }
  }

  expect_failures = [var.tempo]
}

# mk4: the gateway's Service is the Hetzner load balancer (also when the suite runs with vars/contabo-k3s.tfvars).
run "mk4_gateway_and_runners" {
  command = plan
  variables {
    ingressgateway_values_files = ["ingressgateway.yaml"]
  }

  assert {
    condition = (
      length(helm_release.istio_ingressgateway.values) == 1 &&
      yamldecode(helm_release.istio_ingressgateway.values[0]).service.type == "LoadBalancer" &&
      yamldecode(helm_release.istio_ingressgateway.values[0]).service.annotations["load-balancer.hetzner.cloud/uses-proxyprotocol"] == "true"
    )
    error_message = "On mk4 the gateway stays behind Hetzner's load balancer, which sends the PROXY protocol."
  }
}

# The Contabo k3s cluster (vars/contabo-k3s.tfvars): NodePorts behind HAProxy on each worker instead of a load
# balancer, and its own runner scale set.
run "contabo_gateway_and_runners" {
  command = plan
  variables {
    ingressgateway_values_files = ["ingressgateway.yaml", "ingressgateway-nodeport.yaml"]
    runners_scale_set           = "contabo-k3s"
  }

  assert {
    condition = (
      length(helm_release.istio_ingressgateway.values) == 2 &&
      yamldecode(helm_release.istio_ingressgateway.values[1]).service.type == "NodePort" &&
      !can(yamldecode(helm_release.istio_ingressgateway.values[1]).service.annotations) &&
      yamldecode(helm_release.arc_runners.values[1]).runnerScaleSetName == "contabo-k3s"
    )
    error_message = "On the Contabo cluster the gateway is NodePorts (no null annotations: the chart's schema refuses them), and the runners register as contabo-k3s."
  }
}

run "gateway_values_start_with_the_base" {
  command = plan
  variables {
    ingressgateway_values_files = ["ingressgateway-nodeport.yaml"]
  }
  expect_failures = [var.ingressgateway_values_files]
}

# The state guard (cluster.tf): the state remembers the cluster its variables are for, with either variables file.
run "state_remembers_its_cluster" {
  command = plan

  assert {
    condition     = terraform_data.cluster.triggers_replace == var.kube_context
    error_message = "terraform_data.cluster keeps kube_context, so another cluster's variables replace it and prevent_destroy stops the plan."
  }
}

# metrics-server: Helm's on mk4; none where k3s runs its own (the Contabo cluster).
run "metrics_server_where_k3s_runs_none" {
  command = plan
  variables {
    metrics_server = true
  }

  assert {
    condition     = length(helm_release.metrics_server) == 1
    error_message = "With metrics_server, Terraform installs metrics-server."
  }
}

run "no_metrics_server_where_k3s_runs_its_own" {
  command = plan
  variables {
    metrics_server = false
  }

  assert {
    condition     = length(helm_release.metrics_server) == 0
    error_message = "Without metrics_server (k3s's own runs), Terraform installs none."
  }
}

# binfmt (KAN-110): qemu arm64 on every node only where var.binfmt is set (contabo-k3s.tfvars), after Gatekeeper's
# exemption for its installer.
run "binfmt_off_by_default" {
  command = plan

  assert {
    condition     = length(helm_release.binfmt) == 0 && length(kubernetes_namespace_v1.binfmt) == 0
    error_message = "Without var.binfmt there is no binfmt DaemonSet."
  }
}

run "binfmt_where_the_cluster_asks_for_it" {
  command = plan
  variables {
    binfmt = true
  }

  assert {
    condition     = length(helm_release.binfmt) == 1 && helm_release.binfmt[0].namespace == "binfmt"
    error_message = "With var.binfmt, release binfmt is in namespace binfmt."
  }

  assert {
    condition     = kubernetes_namespace_v1.binfmt[0].metadata[0].labels["pod-security.kubernetes.io/enforce"] == "privileged"
    error_message = "Namespace binfmt allows its privileged installer (Pod Security)."
  }
}

# The Kubernetes MCP server (k8s-mcp.tf): nothing while var.k8s_mcp is unset.
run "k8s_mcp_off_by_default" {
  command = plan

  assert {
    condition     = length(helm_release.k8s_mcp) == 0 && length(kubernetes_role_binding_v1.k8s_mcp) == 0
    error_message = "Without var.k8s_mcp no MCP server, namespace or RoleBinding is planned."
  }
}

run "k8s_mcp_reads_the_default_namespaces" {
  command = plan

  variables {
    cloudflare_proxied = true
    cloudflare_access  = { team_domain = "team.cloudflareaccess.com", audiences = ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
    k8s_mcp            = { access_audience = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }
  }

  # A cluster with every default namespace, and kube-system, but without rag (made by mrjithendar/moks-rag).
  override_data {
    target = data.kubernetes_all_namespaces.k8s_mcp[0]
    values = {
      namespaces = [
        "argocd", "cert-manager", "default", "istio-ingress", "istio-system", "jithendar", "k8s-mcp", "kube-system",
        "moks-sre", "monitoring", "observability", "postgres-db", "redis",
      ]
    }
  }

  assert {
    condition     = length(helm_release.k8s_mcp) == 1 && length(kubernetes_role_binding_v1.k8s_mcp) == 9
    error_message = "With var.k8s_mcp: the chart, and a RoleBinding in each default namespace the cluster has."
  }

  assert {
    condition     = !contains(keys(kubernetes_role_binding_v1.k8s_mcp), "rag")
    error_message = "A namespace the cluster does not have yet gets no RoleBinding (the apply would fail)."
  }

  assert {
    condition     = !contains(keys(kubernetes_role_binding_v1.k8s_mcp), "kube-system")
    error_message = "The MCP server never reads kube-system."
  }

  assert {
    condition     = strcontains(helm_release.k8s_mcp[0].values[2], "jithendar") && !strcontains(helm_release.k8s_mcp[0].values[2], "rag")
    error_message = "The chart's readableNamespaces are the namespaces bound, so the server names only those."
  }
}

run "k8s_mcp_never_reads_kube_system" {
  command = plan

  variables {
    cloudflare_proxied = true
    cloudflare_access  = { team_domain = "team.cloudflareaccess.com", audiences = ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
    k8s_mcp            = { access_audience = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", namespaces = ["jithendar", "kube-system"] }
  }

  expect_failures = [var.k8s_mcp]
}

run "k8s_mcp_needs_cloudflare_access" {
  command = plan

  variables {
    k8s_mcp = { access_audience = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }
  }

  expect_failures = [helm_release.k8s_mcp]
}
