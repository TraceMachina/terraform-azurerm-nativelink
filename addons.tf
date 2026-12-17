# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
#
# Prerequisites the NativeLink chart's optional features depend on:
#
#   cas.serviceMonitor / workers.podMonitor / redis.metrics.serviceMonitor
#       need monitoring.coreos.com CRDs. Without them Helm fails the release
#       with "no matches for kind ServiceMonitor".
#   ingress / webOnPrem.ui.ingress
#       need an IngressClass with a controller behind it.
#
# Unlike bare OKE, AKS ships two prerequisites built-in, so no addon is
# installed for them here:
#   - metrics-server (metrics.k8s.io for cas.hpa and workers.specs[*].hpa)
#   - Azure Disk CSI driver (managed-csi / managed-csi-premium StorageClasses)
# ─────────────────────────────────────────────────────────────────────────────

locals {
  addons = var.cluster_addons

  # A public ingress takes clients from api_allowed_cidrs. ACME's HTTP
  # NodePort is opened on its own in network.tf, so 443 stays on the allowlist.
  ingress_restrict_sources = var.ingress_load_balancer == "public" && length(var.api_allowed_cidrs) > 0 && !contains(var.api_allowed_cidrs, "0.0.0.0/0")

  ingress_http_node_port = 30080

  # Azure Standard Load Balancer is L4 TCP pass-through, so gRPC and HTTP/2
  # survive end to end. externalTrafficPolicy: Local preserves client source
  # IPs for access logs and loadBalancerSourceRanges.
  ingress_nginx_values = yamlencode({
    controller = {
      service = merge(
        {
          externalTrafficPolicy = "Local"
          annotations = merge(
            {
              "service.beta.kubernetes.io/azure-load-balancer-health-probe-request-path" = "/healthz"
            },
            var.ingress_load_balancer == "internal" ? {
              "service.beta.kubernetes.io/azure-load-balancer-internal" = "true"
            } : {},
          )
        },
        local.acme_requested ? { nodePorts = { http = local.ingress_http_node_port } } : {},
        local.ingress_restrict_sources ? {
          loadBalancerSourceRanges = var.api_allowed_cidrs
        } : {},
      )

      # A cache artifact is not a web form. The default 1m body cap rejects any
      # blob above it, and the default 60s read timeout kills long-running
      # Execute streams mid-build.
      config = {
        "proxy-body-size"           = "0"
        "proxy-read-timeout"        = "3600"
        "proxy-send-timeout"        = "3600"
        "grpc-read-timeout"         = "3600"
        "grpc-send-timeout"         = "3600"
        "use-http2"                 = "true"
        "allow-snippet-annotations" = "true"
        # Bazel sends its request metadata in a header with dots in its name,
        # which nginx drops by default; NativeLink then cannot tell which build
        # or target an action belongs to. It also passes names with underscores,
        # for every Ingress here: give other applications a controller of their own.
        "ignore-invalid-headers" = "false"
      }

      admissionWebhooks = { enabled = true }
      nodeSelector      = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { cpu = "1", memory = "1Gi" }
      }
    }
  })

  # Scrapes the chart's ServiceMonitors and PodMonitors. Deliberately modest:
  # enough to power the bundled Grafana dashboard and alerts without crowding
  # the system pool.
  kube_prometheus_values = yamlencode({
    # The chart's monitors carry no `release` label, so the operator must be
    # told to select every monitor in the cluster rather than only its own.
    prometheus = {
      prometheusSpec = {
        serviceMonitorSelectorNilUsesHelmValues = false
        podMonitorSelectorNilUsesHelmValues     = false
        ruleSelectorNilUsesHelmValues           = false
        retention                               = "7d"
        nodeSelector                            = { "nativelink.com/pool" = "system" }
        resources = {
          requests = { cpu = "200m", memory = "1Gi" }
          limits   = { cpu = "1", memory = "2Gi" }
        }
        storageSpec = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = var.storage_class_name
              accessModes      = ["ReadWriteOnce"]
              resources        = { requests = { storage = "${var.prometheus_pvc_size_gbs}Gi" } }
            }
          }
        }
      }
    }

    grafana = {
      enabled       = var.cluster_addons.grafana
      adminPassword = try(random_password.grafana[0].result, "")
      nodeSelector  = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }

    nodeExporter = { enabled = false }
    alertmanager = { enabled = false }
    prometheusOperator = {
      nodeSelector = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }
  })
}

resource "random_password" "grafana" {
  count   = local.addons.monitoring && local.addons.grafana ? 1 : 0
  length  = 20
  special = false
}

# ── kube-prometheus-stack ────────────────────────────────────────────────────

resource "kubernetes_namespace" "monitoring" {
  count = local.addons.monitoring ? 1 : 0

  metadata {
    name = "monitoring"
  }

  depends_on = [azurerm_kubernetes_cluster_node_pool.workers]
}

resource "helm_release" "kube_prometheus_stack" {
  count = local.addons.monitoring ? 1 : 0

  name       = "kube-prometheus-stack"
  namespace  = kubernetes_namespace.monitoring[0].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.addon_versions.kube_prometheus_stack

  values = [local.kube_prometheus_values]

  # The CRDs are large enough that the default 300s apply routinely times out
  # on a cold cluster.
  timeout = 1200
  wait    = true

  depends_on = [
    azurerm_kubernetes_cluster.this,
    azurerm_kubernetes_cluster_node_pool.workers,
  ]
}

# ── ingress-nginx ────────────────────────────────────────────────────────────

resource "helm_release" "ingress_nginx" {
  count = local.addons.ingress_nginx ? 1 : 0

  name             = "ingress-nginx"
  namespace        = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = var.addon_versions.ingress_nginx
  create_namespace = true

  values = [local.ingress_nginx_values]

  timeout = 900
  wait    = true

  depends_on = [
    azurerm_kubernetes_cluster.this,
    azurerm_kubernetes_cluster_node_pool.workers,
  ]
}

# ─────────────────────────────────────────────────────────────────────────────
# Certificates for the ingress hosts
#
# Only when ingress_acme_email is set. Without it the module either takes a
# certificate the caller supplies (ingress_tls_cert_pem) or serves plaintext,
# and neither installs cert-manager.
# ─────────────────────────────────────────────────────────────────────────────

resource "helm_release" "cert_manager" {
  count = local.acme_requested ? 1 : 0

  name             = "cert-manager"
  namespace        = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.addon_versions.cert_manager
  create_namespace = true

  set {
    name  = "crds.enabled"
    value = "true"
  }

  set {
    name  = "nodeSelector.nativelink\\.com/pool"
    value = "system"
  }

  timeout = 600
  wait    = true

  depends_on = [
    azurerm_kubernetes_cluster.this,
    helm_release.ingress_nginx,
  ]
}

resource "helm_release" "acme_issuer" {
  count = local.acme_requested ? 1 : 0

  name      = local.acme_issuer_name
  namespace = "cert-manager"
  chart     = "${path.module}/charts/acme-issuer"

  set {
    name  = "email"
    value = var.ingress_acme_email
  }

  set {
    name  = "server"
    value = var.ingress_acme_staging ? "https://acme-staging-v02.api.letsencrypt.org/directory" : "https://acme-v02.api.letsencrypt.org/directory"
  }

  timeout = 300
  wait    = true

  depends_on = [helm_release.cert_manager]
}
