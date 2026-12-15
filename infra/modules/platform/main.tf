terraform {
  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

locals {
  common_labels = {
    "app.kubernetes.io/part-of"    = "tasks"
    "app.kubernetes.io/managed-by" = "terraform"
    "tasks.efrei/environment"      = var.environment
  }
}

# App namespace. Pod Security Admission "restricted": pods that run as root,
# escalate privileges, keep capabilities or skip seccomp are rejected. The
# manifests in k8s/ are written to pass it.
resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = var.app_namespace
    labels = merge(local.common_labels, {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
    })
  }
}

# Monitoring namespace, filled in R6. Node exporters need host access, so it
# is allowed ("privileged") but anything below "restricted" is reported.
resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name = var.monitoring_namespace
    labels = merge(local.common_labels, {
      "pod-security.kubernetes.io/enforce" = "privileged"
      "pod-security.kubernetes.io/warn"    = "restricted"
    })
  }
}

# Caps what the app namespace can consume, so a runaway deployment cannot
# starve the monitoring stack or the node.
resource "kubernetes_resource_quota_v1" "app" {
  metadata {
    name      = "tasks"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.common_labels
  }

  spec {
    hard = {
      "requests.cpu"           = var.quota.requests_cpu
      "requests.memory"        = var.quota.requests_memory
      "limits.cpu"             = var.quota.limits_cpu
      "limits.memory"          = var.quota.limits_memory
      "pods"                   = var.quota.pods
      "persistentvolumeclaims" = var.quota.pvcs
      "requests.storage"       = var.quota.storage
    }
  }
}

# With a cpu/memory quota, every container must declare requests and limits.
# These defaults apply to containers that don't (debug or test pods).
resource "kubernetes_limit_range_v1" "app" {
  metadata {
    name      = "defaults"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.common_labels
  }

  spec {
    limit {
      type = "Container"
      default = {
        cpu    = "500m"
        memory = "256Mi"
      }
      default_request = {
        cpu    = "100m"
        memory = "128Mi"
      }
    }
  }
}
