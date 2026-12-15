locals {
  name = "tasks-${var.environment}"
}

module "cluster" {
  source = "./modules/cluster"

  name         = local.name
  node_image   = var.node_image
  worker_count = var.worker_count
  # Git-ignored. Applying never edits ~/.kube/config behind your back.
  kubeconfig_path = abspath("${path.root}/kubeconfig-${var.environment}.yaml")
}
