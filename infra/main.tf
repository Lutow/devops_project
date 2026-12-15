locals {
  name = "tasks-${var.environment}"
}

# One Terraform workspace (= one state) per environment. Without this, applying
# "staging" on a machine that holds the "local" state would destroy the local
# cluster to replace it. Select it first:
#   terraform workspace select -or-create <environment>
resource "terraform_data" "workspace_guard" {
  input = var.environment

  lifecycle {
    precondition {
      condition     = terraform.workspace == var.environment
      error_message = "Workspace \"${terraform.workspace}\" does not match environment \"${var.environment}\". Run: terraform workspace select -or-create ${var.environment}"
    }
  }
}

module "cluster" {
  source     = "./modules/cluster"
  depends_on = [terraform_data.workspace_guard]

  name         = local.name
  node_image   = var.node_image
  worker_count = var.worker_count
  # Git-ignored. Applying never edits ~/.kube/config behind your back.
  kubeconfig_path = abspath("${path.root}/kubeconfig-${var.environment}.yaml")
}

module "platform" {
  source = "./modules/platform"

  environment          = var.environment
  app_namespace        = local.name # = namespace of k8s/overlays/<environment>
  monitoring_namespace = "monitoring"
  quota                = var.app_quota
}
