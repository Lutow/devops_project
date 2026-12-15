output "cluster_name" {
  description = "kind cluster name (kind load docker-image ... --name <this>)."
  value       = module.cluster.name
}

output "kubeconfig_path" {
  description = "Kubeconfig of the cluster: export KUBECONFIG=<this>."
  value       = module.cluster.kubeconfig_path
}

output "kube_context" {
  description = "kubectl context name inside that kubeconfig."
  value       = module.cluster.context_name
}

output "api_endpoint" {
  description = "Kubernetes API server endpoint."
  value       = module.cluster.endpoint
}
