terraform {
  required_providers {
    kind = {
      source = "tehcyx/kind"
    }
  }
}

# Kubernetes in Docker: every node is a container on the host (laptop or CI
# runner). One control plane, N workers, all on the same pinned node image.
resource "kind_cluster" "this" {
  name            = var.name
  node_image      = var.node_image
  wait_for_ready  = true
  kubeconfig_path = var.kubeconfig_path

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"

    node {
      role = "control-plane"
    }

    dynamic "node" {
      for_each = range(var.worker_count)
      content {
        role = "worker"
      }
    }
  }
}
