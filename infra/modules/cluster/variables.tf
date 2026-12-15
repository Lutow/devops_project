variable "name" {
  description = "kind cluster name."
  type        = string
}

variable "node_image" {
  description = "kind node image (pinned by digest)."
  type        = string
}

variable "worker_count" {
  description = "Number of worker nodes next to the control plane."
  type        = number
}

variable "kubeconfig_path" {
  description = "Absolute path where the cluster kubeconfig is written."
  type        = string
}
