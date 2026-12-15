output "app_namespace" {
  value = kubernetes_namespace_v1.app.metadata[0].name
}

output "monitoring_namespace" {
  value = kubernetes_namespace_v1.monitoring.metadata[0].name
}
