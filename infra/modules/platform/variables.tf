variable "environment" {
  description = "Environment name (label on the namespaces)."
  type        = string
}

variable "app_namespace" {
  description = "Namespace of the Tasks API and its database."
  type        = string
}

variable "monitoring_namespace" {
  description = "Namespace reserved for the monitoring stack (Prometheus, Grafana, Loki)."
  type        = string
}

variable "quota" {
  description = "ResourceQuota of the app namespace."
  type = object({
    requests_cpu    = string
    requests_memory = string
    limits_cpu      = string
    limits_memory   = string
    pods            = number
    pvcs            = number
    storage         = string
  })
}
