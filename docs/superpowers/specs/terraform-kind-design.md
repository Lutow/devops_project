# R5 — Infrastructure as Code with Terraform on kind (design)

Status: approved

## Intent

Provision the infrastructure the Tasks API runs on with Terraform, meeting
requirement R5: Terraform code in `infra/` that creates the cluster, the
namespaces and supporting resources; variables, outputs and a documented state
approach; `terraform validate` and `terraform plan` in the pipeline; an
ephemeral environment created and destroyed automatically. No budget: everything
runs on kind (Kubernetes in Docker), locally and on GitHub runners.

## Goals

- `terraform apply` in `infra/` gives a ready cluster (kind) with the app and
  monitoring namespaces and their guardrails; `terraform destroy` removes it all.
- Same code locally (workspace `local`) and in CI (workspace `staging`).
- CI: a `terraform` job runs `fmt -check`, `validate`, `plan` on every PR and push.
- CI: the `deploy` job creates its cluster with `terraform apply` instead of
  `helm/kind-action`, deploys and smoke-tests the app, then **always** runs
  `terraform destroy` → one ephemeral environment per PR (and per develop push).
- The project can be rebuilt from scratch from the README.

## Non-goals

- Any paid / real cloud provider (no budget). The README hybrid/multi-cloud
  section already explains how modules per provider would plug in.
- Deploying the application with Terraform: the app keeps its own lifecycle
  (`scripts/k8s-deploy.sh`, Kustomize). Terraform = infrastructure only.
- Installing the monitoring stack (R6). R5 only creates the `monitoring` namespace.
- Remote state backend (would need an external account and a CI token).
- NetworkPolicies (app-level policy, bonus, later in `k8s/`).

## Anti-goals

- Plan must not need a running cluster or Docker (runs in a plain CI job):
  no `kubernetes_manifest`, no data sources reading the cluster.
- No secret in Terraform code, variables or outputs committed.
- The existing workflow (`scripts/k8s-deploy.sh`, overlays) must keep working.

## Approaches considered

| Approach | Trade-off | Decision |
|---|---|---|
| **A. One root module, `cluster` + `platform` modules**, kubernetes provider configured from the kind cluster's outputs | One `apply` / one `destroy`; must avoid resources that need the API at plan time | **Chosen** |
| B. Two root stacks (cluster, then platform) | Cleanest separation; two states and ordering to manage locally and in CI | Rejected |
| C. Terraform for the cluster only, namespaces by script | Least code; too thin for "cluster, namespace, supporting resources" | Rejected |

Platform: kind via the `tehcyx/kind` provider (embeds kind v0.33.0, same as today).

## Layout

```
infra/
├── versions.tf            # terraform >= 1.17, providers pinned (~>), lock file committed
├── providers.tf           # kind; kubernetes configured from module.cluster outputs
├── variables.tf           # worker_count, node_image, app_quota
├── main.tf                # module "cluster" + module "platform"
├── outputs.tf
├── .terraform.lock.hcl    # hashes for linux_amd64, windows_amd64, darwin_arm64
└── modules/
    ├── cluster/           # kind_cluster (control-plane + N workers), kubeconfig file
    └── platform/          # namespaces, ResourceQuota, LimitRange
```

## Key design decisions

**Variables.**
- No `environment` variable: the environment is the Terraform workspace
  (`local` | `staging`, see Workspaces). It names everything: cluster
  `tasks-<environment>`, app namespace `tasks-<environment>` (matches the
  overlays' namespaces).
- `worker_count` (number, default 2, 0–3): 1 control-plane + N workers, so the
  API replicas' anti-affinity and the PDB are meaningful.
- `node_image` (string, default `kindest/node:v1.37.0@sha256:a1ed56cf…`, pinned
  by digest as in CI today).
- `app_quota` (object with defaults): ResourceQuota values, sized for 2 API
  replicas + 1 surge pod + Postgres + test pods (requests cpu 2 / memory 2Gi,
  limits cpu 4 / memory 4Gi, 20 pods, 5 PVCs, 10Gi storage).

**Cluster module.** `kind_cluster` with `wait_for_ready = true`, the pinned
node image and a `kind_config` with the node roles. The kubeconfig is written
to a git-ignored file `infra/kubeconfig-<environment>.yaml`
(`kubeconfig_path`), so applying never touches `~/.kube/config` implicitly.
Outputs: `name`, `endpoint`, `kubeconfig_path`, `context_name`, credentials
(sensitive, consumed by the provider only).

**Platform module.**
- Namespace `tasks-<environment>` with Pod Security Admission labels
  `enforce=restricted` (the manifests already comply: non-root, seccomp,
  no privilege escalation, capabilities dropped) and standard labels.
- Namespace `monitoring` with `enforce=privileged` (node-exporter needs host
  access in R6), `warn=restricted`.
- `ResourceQuota` and `LimitRange` (default requests/limits for containers that
  set none, e.g. debug pods) in the app namespace.
- Typed resources only (`kubernetes_namespace_v1`, `kubernetes_resource_quota_v1`,
  `kubernetes_limit_range_v1`): plannable without a cluster.

**Outputs.** `cluster_name`, `kubeconfig_path`, `kube_context`,
`app_namespace`, `monitoring_namespace`, `api_endpoint`, and `next_steps`
(the exact commands to load the image and deploy).

**Workspaces.** One Terraform workspace per environment (separate states), and
the workspace *is* the environment (`local.environment = terraform.workspace`).
A first version took `-var environment` and checked it against the workspace
with a precondition, but preconditions and variable validations are skipped by
`destroy`: `destroy -var environment=staging` from the `local` workspace
destroyed the local cluster. With no variable, a mismatch cannot be expressed.
A `terraform_data` precondition refuses any workspace other than `local` or
`staging` (`default` included).
CI runs `terraform workspace select -or-create staging`.

**State.** Local backend, documented: `infra/terraform.tfstate.d/<env>/` (git-ignored,
already covered by `.gitignore`). In CI, apply and destroy run in the same job,
so the state lives and dies with the runner. The README explains why (no
budget, ephemeral environments) and how to move to a remote backend
(S3/GCS/AzureRM/HCP) with locking for a shared long-lived environment.

**Deploy script.** `scripts/k8s-deploy.sh` no longer creates the namespace if
it exists (Terraform owns it); it still creates it when missing, so the
script also works on a cluster made without Terraform.

**CI.**
- New job `terraform` (PR + push, parallel to lint/test): `hashicorp/setup-terraform`
  pinned by SHA, Terraform 1.17.x, `fmt -check -recursive`, `init`,
  `validate`, `plan` in the `staging` workspace (plan in the job summary).
  Fails the pipeline on any error. Trivy's existing fs misconfig scan also
  covers `infra/`.
- `deploy` job: `setup-terraform` → `terraform init` + `apply -auto-approve`
  in the `staging` workspace (replaces `helm/kind-action`) → `KUBECONFIG` from
  the output → load image with the `kind` CLI (installed by the pinned
  `helm/kind-action` with `install_only: true`, kind v0.33.0) → deploy
  → smoke tests → summary → **`terraform destroy` whenever apply started** (`if: always() &&
  steps.apply.outcome != 'skipped'`, from a saved plan so the client key is not
  printed).
  The `deploy` job needs the `terraform` job (no apply of unvalidated code).

**Local workflow (README).** `cd infra && terraform init && terraform workspace select
-or-create local && terraform apply`, then the existing build / `kind load` / deploy
commands with cluster `tasks-local` and `KUBECONFIG=infra/kubeconfig-local.yaml`;
`terraform destroy` to remove everything.

## Left to the builder

Exact LimitRange defaults, label sets, summary formatting, whether `next_steps`
is a heredoc output.

## On the user's machine

Terraform is not installed: `winget install Hashicorp.Terraform`.
