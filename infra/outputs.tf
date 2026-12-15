output "cluster_name" {
  description = "kind cluster name (kind load docker-image ... --name <this>)."
  value       = module.cluster.name
}

output "kubeconfig_path" {
  description = "Kubeconfig of the cluster: export KUBECONFIG=<this>."
  value       = abspath(module.cluster.kubeconfig_path)
}

output "kube_context" {
  description = "kubectl context name inside that kubeconfig."
  value       = module.cluster.context_name
}

output "api_endpoint" {
  description = "Kubernetes API server endpoint."
  value       = module.cluster.endpoint
}

output "app_namespace" {
  description = "Namespace the app is deployed to (scripts/k8s-deploy.sh <environment> ...)."
  value       = module.platform.app_namespace
}

output "monitoring_namespace" {
  description = "Namespace reserved for the monitoring stack."
  value       = module.platform.monitoring_namespace
}

output "next_steps" {
  description = "Commands to deploy the app on this environment (Git Bash / Linux / macOS)."
  value       = <<-EOT
    export KUBECONFIG=${abspath(module.cluster.kubeconfig_path)}
    sha=$(git rev-parse --short HEAD)
    docker build --build-arg APP_VERSION=$sha -t tasks-api:$sha .
    kind load docker-image tasks-api:$sha --name ${module.cluster.name}
    scripts/k8s-deploy.sh ${var.environment} tasks-api:$sha "$sha $(git log -1 --format=%s)"
  EOT
}
