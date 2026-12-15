variable "environment" {
  description = "Environment name. Names the cluster and the app namespace (tasks-<environment>), matching the Kustomize overlay k8s/overlays/<environment>."
  type        = string

  validation {
    condition     = contains(["local", "staging"], var.environment)
    error_message = "environment must be \"local\" or \"staging\" (one Kustomize overlay each)."
  }
}

variable "worker_count" {
  description = "Number of kind worker nodes next to the control plane. 2 lets the API replicas spread over nodes."
  type        = number
  default     = 2

  validation {
    condition     = var.worker_count >= 0 && var.worker_count <= 3 && floor(var.worker_count) == var.worker_count
    error_message = "worker_count must be an integer between 0 and 3 (every node is a container on this machine)."
  }
}

variable "node_image" {
  description = "kind node image, pinned by digest (Kubernetes version of the cluster)."
  type        = string
  default     = "kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
}

variable "app_quota" {
  description = "ResourceQuota of the app namespace. Sized for 2 API replicas + 1 rolling-update surge pod + Postgres + short-lived test pods."
  type = object({
    requests_cpu    = optional(string, "2")
    requests_memory = optional(string, "2Gi")
    limits_cpu      = optional(string, "4")
    limits_memory   = optional(string, "4Gi")
    pods            = optional(number, 20)
    pvcs            = optional(number, 5)
    storage         = optional(string, "10Gi")
  })
  default = {}
}
