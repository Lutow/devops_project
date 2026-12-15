terraform {
  required_version = ">= 1.17, < 2.0"

  required_providers {
    kind = {
      source  = "tehcyx/kind"
      version = "~> 0.13.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.6"
    }
  }

  # State: local backend on purpose (see README, "Infrastructure"). Every
  # environment is a throwaway kind cluster: in CI, apply and destroy run in
  # the same job, so the state lives and dies with the runner.
}
