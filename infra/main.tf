locals {
  # The environment IS the Terraform workspace: one workspace (= one state) per
  # environment, and no -var that could contradict it. Applying "staging" on top
  # of the "local" state (which would replace the local cluster), or destroying
  # the wrong one, is impossible by construction:
  #   terraform workspace select -or-create <environment>
  environment = terraform.workspace
  name        = "tasks-${local.environment}"
}

resource "terraform_data" "workspace_guard" {
  input = local.environment

  lifecycle {
    precondition {
      condition     = contains(["local", "staging"], local.environment)
      error_message = "Workspace \"${local.environment}\" is not an environment (one Kustomize overlay each). Run: terraform workspace select -or-create local (or staging)"
    }
  }
}

module "cluster" {
  source     = "./modules/cluster"
  depends_on = [terraform_data.workspace_guard]

  name         = local.name
  node_image   = var.node_image
  worker_count = var.worker_count
  # Git-ignored; applying never edits ~/.kube/config behind your back.
  # Relative to infra/ (Terraform's working directory, also with -chdir):
  # an absolute path would be stored in the state, and any other spelling of
  # it (case on Windows, moved folder) would force replacing the cluster.
  kubeconfig_path = "kubeconfig-${local.environment}.yaml"
}

module "platform" {
  source = "./modules/platform"

  environment          = local.environment
  app_namespace        = local.name # = namespace of k8s/overlays/<environment>
  monitoring_namespace = "monitoring"
  quota                = var.app_quota
}
