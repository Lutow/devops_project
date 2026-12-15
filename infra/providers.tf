provider "kind" {}

# Configured from the cluster created in this same run. Only typed resources
# are used, so `terraform plan` works before the cluster exists (values are
# simply "known after apply").
provider "kubernetes" {
  host                   = module.cluster.endpoint
  client_certificate     = module.cluster.client_certificate
  client_key             = module.cluster.client_key
  cluster_ca_certificate = module.cluster.cluster_ca_certificate
}
