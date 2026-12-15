# Tasks API — DevOps project

A deliberately small REST API (FastAPI + PostgreSQL) used to practice the full
DevOps toolchain: CI/CD, security scanning, containerization, deployment on
Kubernetes, infrastructure as code, monitoring and incident handling. The
application is simple on purpose: the project is about **operating** it. Every
environment is a throwaway Kubernetes cluster (kind) on one machine, so the
whole project is rebuilt from a clone with no cloud account and no cost
([Quick start](#quick-start-rebuild-everything-from-scratch)).

| Where to look | What |
|---|---|
| [Quick start](#quick-start-rebuild-everything-from-scratch) | prerequisites, run, deploy, destroy, from an empty machine |
| [docs/architecture.md](docs/architecture.md) | architecture, environments, design decisions and their limits |
| [docs/observability.md](docs/observability.md) | metrics, SLOs, alerts, dashboard, centralized logs and LogQL queries |
| [docs/runbook.md](docs/runbook.md) | what to do for each alert |
| [docs/incident-timeline.md](docs/incident-timeline.md), [docs/postmortem.md](docs/postmortem.md) | the real incident, timeline and blameless post-mortem |
| [docs/contributions.md](docs/contributions.md), [docs/genai-usage.md](docs/genai-usage.md) | who did what, and the GenAI usage declaration |

## Architecture

End to end, from a commit to a monitored deployment:

```
 developer ── push ──> feature/* ── PR + review ──> develop ── PR + review ──> main
                                        │
                                        ▼
   GitHub Actions (.github/workflows/ci.yml)
   lint · tests (80 % coverage) · Trivy (dependencies, Dockerfile, manifests, Terraform)
   terraform fmt/validate/plan · alert-rule tests, dashboard and Helm chart checks
                                        │ every check green
                                        ▼
   docker build ── Trivy image scan ──> GHCR  ghcr.io/<owner>/<repo>/tasks-api:<commit sha>
                                        │ (pushed after merge only: immutable tag)
                                        ▼
   deploy job: terraform apply ──> kind cluster ──> kubectl apply -k ──> smoke tests ──> terraform destroy
               (ephemeral: one per PR and per push to develop, always destroyed)

   Same building blocks, by hand, on your machine:

   terraform apply ──> kind cluster "tasks-local" ─┬─ namespace tasks-local: API ×2 + PostgreSQL
   (infra/)            1 control plane, 2 workers  └─ namespace monitoring: Prometheus, Alertmanager,
                                                      Grafana, Loki, Alloy   (scripts/monitoring-deploy.sh)
```

| Component | Tech | Role |
|-----------|------|------|
| `api` | Python 3.12, FastAPI, SQLAlchemy | REST API, `/health`, `/metrics` |
| `db`  | PostgreSQL 17 (container) | Persistence |
| `monitoring` | Prometheus, Alertmanager, Grafana, Loki, Alloy (Helm) | Metrics, SLO dashboard, alerts, centralized logs |

On Kubernetes (namespace `tasks-<env>`):

```
              Service tasks-api (ClusterIP :80)
                         │
        ┌────────────────┴────────────────┐
  Pod tasks-api (1/2)              Pod tasks-api (2/2)     Deployment, RollingUpdate
        └────────────────┬────────────────┘                 ConfigMap + Secret (env)
               Service postgres (headless :5432)
                         │
                  Pod postgres-0  ── PVC data-postgres-0 (1Gi)   StatefulSet
```

and, next to it, in namespace `monitoring` (see [Monitoring](#monitoring)):

```
  tasks-api pods ──/metrics──> Prometheus ──rules──> Alertmanager
        │                          └────────> Grafana <──── Loki <── Alloy
        └──── stdout (JSON logs) ───────────────────────────────────┘
```

## Quick start: rebuild everything from scratch

**Prerequisites** (all free, no cloud account):

| Tool | Version | Used for |
|---|---|---|
| Git, Bash, `openssl` | any (on Windows: Git for Windows, run the commands in **Git Bash**) | clone, scripts, password generation |
| Docker | running, about 5 GB of RAM available to it | image build, kind nodes |
| [Terraform](https://developer.hashicorp.com/terraform/install) | >= 1.17 | the cluster and its namespaces |
| [kind](https://kind.sigs.k8s.io/) | 0.33 (tested) | `kind load` of the image into the cluster |
| `kubectl` | any recent | deploy, inspect |
| [Helm](https://helm.sh/docs/intro/install/) | 4.x (tested) | monitoring stack |
| Python 3.12 | optional | only to run the tests ([Develop & test](#develop--test)) |

(`winget install Hashicorp.Terraform Kubernetes.kind Helm.Helm`, or `brew install terraform kind helm`.)

```bash
git clone https://github.com/Lutow/devops_project.git && cd devops_project

# 1. Infrastructure: kind cluster, namespaces, quotas (about 1 min)
terraform -chdir=infra init
terraform -chdir=infra workspace select -or-create local     # the workspace is the environment
terraform -chdir=infra apply
export KUBECONFIG=$(terraform -chdir=infra output -raw kubeconfig_path)

# 2. Database credentials (git-ignored, generated here, never committed)
printf 'POSTGRES_USER=app\nPOSTGRES_PASSWORD=%s\n' "$(openssl rand -hex 16)" > k8s/overlays/local/secrets.env

# 3. Build the image and deploy the app (about 1 min)
sha=$(git rev-parse --short HEAD)
docker build --build-arg APP_VERSION=$sha -t tasks-api:$sha .
kind load docker-image tasks-api:$sha --name tasks-local
scripts/k8s-deploy.sh local tasks-api:$sha "$sha $(git log -1 --format=%s)"

# 4. Check it works
kubectl -n tasks-local port-forward svc/tasks-api 8000:80 &
scripts/smoke-test.sh http://localhost:8000 $sha             # "Smoke tests passed"
curl localhost:8000/docs                                      # OpenAPI UI

# 5. Monitoring: Prometheus, Alertmanager, Grafana, Loki, Alloy (about 3 min)
scripts/monitoring-deploy.sh                                  # prints how to open the UIs
scripts/generate-traffic.sh http://localhost:8000 300 4       # something to look at
```

Give Prometheus about a minute after step 5 before its targets and rules show
up. The Grafana password is printed by the script's last lines, and the
dashboard is *Tasks API: service overview*.

**Destroy** everything (cluster included, nothing is left on the machine):

```bash
terraform -chdir=infra destroy
```

This path was replayed from a fresh clone of `develop` on 2026-12-15 (the
`staging` workspace, so as not to touch an existing `local` cluster): cluster in
under a minute, app Ready and smoke tests green in about a minute, monitoring
with 2 healthy `tasks-api` targets and 12 rules loaded in about three,
`destroy` removing the 6 resources. Without Kubernetes, `docker compose up`
runs the API and PostgreSQL ([Run locally](#run-locally)). Each step is
detailed below: [Infrastructure](#infrastructure-terraform),
[Deploy on Kubernetes](#deploy-on-kubernetes), [Monitoring](#monitoring).

## Endpoints

| Method | Path | Description |
|--------|------|-------------|
| GET | `/tasks` | List tasks |
| POST | `/tasks` | Create a task `{"title": "..."}` |
| GET | `/tasks/{id}` | Get a task |
| PATCH | `/tasks/{id}` | Update `title` and/or `done` |
| DELETE | `/tasks/{id}` | Delete a task |
| GET | `/health` | Health incl. DB check — `200` ok / `503` DB unreachable |
| GET | `/health/live` | Liveness only (no dependency check) |
| GET | `/metrics` | Prometheus metrics |
| GET | `/docs` | OpenAPI UI |

## Observability

**Logs**: one JSON object per line on stdout. Each request produces a
`request completed` line with `method`, `path`, `route`, `status_code`,
`duration_ms`, `client_ip` and a `request_id` (taken from the `X-Request-ID`
header or generated, and returned in the response). All log lines emitted
while serving a request carry the same `request_id`. `/health` and `/metrics`
requests are logged at DEBUG to avoid probe noise.

**Metrics** (`/metrics`):

| Metric | Type | Labels |
|--------|------|--------|
| `http_requests_total` | counter | `method`, `path` (route template), `status` |
| `http_request_duration_seconds` | histogram | `method`, `path` |
| `http_requests_in_progress` | gauge | |
| `app_database_up` | gauge | 1/0, updated on each `/health` call |
| `app_tasks_created_total` | counter | |
| `app_info` | gauge | `version` (commit SHA) |

Plus default Python process metrics.

### Monitoring

Prometheus, Alertmanager, Grafana, Loki and Alloy, deployed by one script on any
cluster that runs the app (after the Terraform and Kubernetes steps below):

```bash
export KUBECONFIG=$(terraform -chdir=infra output -raw kubeconfig_path)
scripts/monitoring-deploy.sh                    # ~5 min, idempotent
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d   # user: admin
scripts/generate-traffic.sh http://localhost:8000 300 4    # something to look at
```

- **Dashboard** *Tasks API: service overview*: SLI and error budget, traffic,
  latency, pods, logs.
- **SLOs**: 99.5 % of requests not 5xx and 95 % under 500 ms, over 30 days.
- **Alerts** (symptom-based, unit-tested with `promtool` in CI): error budget
  fast and slow burn, p95 latency, no available replica, database unreachable.
- **Logs** in Loki, with the LogQL queries to find failed or slow requests.

Details, thresholds, and every example query: [docs/observability.md](docs/observability.md).

### Incident handling

- **[Runbook](docs/runbook.md)**: what to do for each alert (high error rate,
  high latency, API unavailable, database unreachable) and how to roll back a
  release. Every alert links to its section.
- **[Incident timeline](docs/incident-timeline.md)** and
  **[post-mortem](docs/postmortem.md)**: a real fault injected on the cluster
  (a column renamed by hand in PostgreSQL: `/tasks` fails with 500 while every
  probe stays green), detected by the `FastBurn` alert after 3 min 13 s and fixed
  in under 4 min, with the root cause, five whys and dated actions.

## Run locally

```bash
cp .env.example .env          # then set a real POSTGRES_PASSWORD
docker compose up --build
curl localhost:8000/health
```

## Develop & test

```bash
python -m venv .venv && source .venv/bin/activate   # Windows: .venv\Scripts\activate
pip install -r requirements-dev.txt
ruff check . && ruff format --check .
pytest                      # unit tests on in-memory SQLite, coverage gate 80 %
```

Postgres integration tests (concurrent startup of several replicas) run in CI
against a Postgres service container. Locally they are skipped unless
`TEST_POSTGRES_URL` points at a **throwaway** database (its tables are
dropped), e.g. the kind one through `kubectl -n tasks-local port-forward
pod/postgres-0 5433:5432`:

```bash
TEST_POSTGRES_URL=postgresql+psycopg://app:<password>@localhost:5433/tasks pytest tests/test_db_postgres.py
```

### Dependencies

`requirements.in` / `requirements-dev.in` list the direct dependencies.
`requirements.txt` / `requirements-dev.txt` are **generated lock files**: the
full dependency tree, pinned and hash-verified, valid on Linux and Windows.
After editing a `.in` file, regenerate the locks (needs `pip install uv`):

```bash
uv pip compile requirements.in --universal --python-version 3.12 --generate-hashes -o requirements.txt
uv pip compile requirements-dev.in --universal --python-version 3.12 --generate-hashes -c requirements.txt -o requirements-dev.txt
```

## Container image

- **Multi-stage**: the builder stage installs the locked dependencies into a
  venv; the runtime stage only receives that venv and the `app/` code. No pip,
  no build cache, no tests or tooling in the final image.
- **Non-root**: runs as UID/GID `10001` (no shell, no home). Code and
  dependencies are owned by root, so the process cannot modify them.
- **No secrets**: `.dockerignore` is an allowlist (only `app/` and
  `requirements.txt` enter the build context); `DATABASE_URL` has no default
  and is injected at runtime.
- **Pinned**: base images pinned by version + digest (`python:3.12.16-slim-trixie`,
  `postgres:17.12-alpine3.25`), Python packages pinned + hash-checked.

## Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `DATABASE_URL` | **required** | SQLAlchemy URL, e.g. `postgresql+psycopg://user:pass@db:5432/tasks` |
| `LOG_LEVEL` | `INFO` | Log level |
| `APP_VERSION` | `dev` | Set at image build time to the commit SHA |
| `DB_CONNECT_RETRIES` | `10` | Startup attempts while waiting for the DB |
| `DB_CONNECT_DELAY_S` | `2` | Delay between attempts |

## Branching model

```
feature/* ──PR──> develop ──PR (merge commit only)──> main
                  (default branch, staging)           (releases, production)
```

Both `develop` and `main` are protected by rulesets
(`.github/rulesets/`): no direct push, no force push, no deletion, PR with one
approval from someone other than the last pusher. `main` only accepts merge
commits so it never diverges from `develop`.

## CI/CD pipeline (`.github/workflows/ci.yml`)

```
lint ───────────┐
test ───────────┼──> image (build → Trivy scan → push :<sha>) ──┐
dependency-scan ┘     (PR: image passed as an artifact)          │
terraform ───────────────────────────────────────────────────────┼──> deploy
(fmt, validate, plan)                                            │   (PR preview / staging)
monitoring ──────────────────────────────────────────────────────┘
(alert rule tests, dashboard, charts)
                     deploy = terraform apply → deploy → smoke tests → terraform destroy
```

| Event | lint / test / scans / terraform plan / monitoring checks / image build+scan | push image `:<sha>` | ephemeral env: apply, deploy, smoke tests, destroy |
|-------|:---:|:---:|:---:|
| PR into `develop` or `main` | ✅ | | ✅ PR preview (image from artifact) |
| push to `develop` (merged PR) | ✅ | ✅ | ✅ staging (image from GHCR) |
| push to `main` (release) | ✅ | ✅ | production: next iteration |

| Job | What | Fails the pipeline when |
|-----|------|-------------------------|
| `lint` | Ruff lint (incl. bandit security rules) + format check | any finding |
| `test` | Pytest + coverage, with a Postgres service container for the integration tests | a test fails or coverage < 80 % |
| `dependency-scan` | Trivy fs: dependencies, secrets, Dockerfile, Kubernetes and Terraform misconfig | a CRITICAL finding with a fix available |
| `terraform` | `terraform fmt -check`, `init`, `validate`, `plan` of the staging environment (plan in the job summary) | unformatted code, invalid configuration or plan error |
| `monitoring` | `promtool check` and 14 unit tests of the alert rules, dashboard JSON validity, the three Helm charts render with `monitoring/values/` (`scripts/check-monitoring.sh`) | a rule test fails, invalid rule, dashboard or chart |
| `image` | Build image, Trivy image scan; push to GHCR tagged with the full commit SHA (develop/main) or export it as a 1-day artifact (PR) | a CRITICAL finding with a fix available |
| `deploy` | `terraform apply` (kind cluster + namespaces), load the SHA image, `scripts/k8s-deploy.sh staging`, `scripts/smoke-test.sh`, then **always** `terraform destroy` | apply fails, rollout not complete in 180 s or a smoke test fails |

- HIGH and CRITICAL findings are always printed in the job log (non-blocking
  report step); only fixable CRITICAL findings block.
- On pull requests the image is built and scanned but **never pushed**: it
  reaches the deploy job as a workflow artifact. A PR that breaks the
  deployment fails before it can be merged. Manual runs on other branches
  build and scan only.
- Image tags are immutable: the pipeline never overwrites an existing SHA tag.
  Images live at `ghcr.io/<owner>/<repo>/tasks-api:<commit-sha>`.
- All third-party actions are pinned to a commit SHA (mutable tags can be
  hijacked, cf. the March 2026 trivy-action compromise, CVE-2026-33634).

**PR preview and staging** are ephemeral environments created by Terraform on
the GitHub runner (see [Ephemeral environments in CI](#ephemeral-environments-in-ci)),
deployed with the same overlay and script as locally, smoke-tested, then
destroyed. The job summaries show the Terraform plan, the pods and the
rollout history.

## Infrastructure (Terraform)

`infra/` provisions everything the app runs on: a **kind** cluster
(Kubernetes in Docker, no cloud account and no cost) and the platform
resources inside it. The app itself is deployed separately by
`scripts/k8s-deploy.sh`: infrastructure and application have their own
lifecycles.

```
infra/
├── versions.tf            # Terraform >= 1.17, providers pinned, lock file committed
├── providers.tf           # kind; kubernetes configured from the new cluster
├── variables.tf
├── main.tf                # workspace guard + modules
├── outputs.tf
└── modules/
    ├── cluster/           # kind_cluster: 1 control plane + N workers, pinned node image
    └── platform/          # namespaces, Pod Security, ResourceQuota, LimitRange
```

What `terraform apply` creates for an environment `<env>`:

| Resource | Details |
|---|---|
| kind cluster `tasks-<env>` | 1 control plane + 2 workers (Kubernetes 1.37, image pinned by digest); kubeconfig written to `infra/kubeconfig-<env>.yaml` (git-ignored), `~/.kube/config` is not touched |
| Namespace `tasks-<env>` | the app's namespace (same as `k8s/overlays/<env>`), Pod Security Admission **`restricted`**: pods running as root, keeping capabilities or without seccomp are rejected |
| ResourceQuota `tasks` | requests 2 CPU / 2Gi, limits 4 CPU / 4Gi, 20 pods, 5 PVCs, 10Gi storage: room for 2 API replicas, a rolling-update surge pod, Postgres and test pods |
| LimitRange `defaults` | default requests 100m / 128Mi and limits 500m / 256Mi for containers that declare none |
| Namespace `monitoring` | where `scripts/monitoring-deploy.sh` installs Prometheus, Grafana, Loki and Alloy; Pod Security `privileged` (node exporters need host access), warnings at `restricted` |

**Variables**

| Name | Default | Description |
|---|---|---|
| `worker_count` | `2` | kind worker nodes (0–3) |
| `node_image` | `kindest/node:v1.37.0@sha256:…` | Kubernetes version of the cluster |
| `app_quota` | see above | ResourceQuota values (object, every field optional) |

There is no `environment` variable: the environment is the Terraform
workspace (`local` or `staging`), see below.

**Outputs**: `cluster_name`, `kubeconfig_path`, `kube_context`,
`api_endpoint`, `app_namespace`, `monitoring_namespace`, `next_steps` (the
commands to build, load and deploy the app on that environment).

### Create and destroy an environment

**Prerequisites**: Docker, [Terraform](https://developer.hashicorp.com/terraform/install)
>= 1.17 (`winget install Hashicorp.Terraform`, `brew install terraform`),
`kubectl`, [kind](https://kind.sigs.k8s.io/) (for `kind load`).

```bash
cd infra
terraform init
terraform workspace select -or-create local   # the workspace is the environment
terraform apply                               # ~1 min: cluster + namespaces + guardrails
terraform output -raw next_steps
cd ..

terraform -chdir=infra destroy   # removes the cluster and everything in it
```

The workspace **is** the environment: it names the cluster
(`tasks-<workspace>`), the namespace and the kubeconfig, and each workspace
has its own state. Applying `staging` on top of the `local` state (which
would replace the local cluster), or destroying one environment from
another's state, cannot happen. Any workspace other than `local` or
`staging` (`default` included) is refused at `plan` / `apply`.

**Changing the cluster itself** (`worker_count`, `node_image`): kind cannot
resize a cluster, so Terraform replaces it. The `kubernetes` provider is
configured from that same cluster, and while it is being replaced Terraform
can no longer read the namespaces (`Failed to read namespace`), even for a
`destroy`. Recreate the environment in two steps:

```bash
terraform -chdir=infra destroy -refresh=false
terraform -chdir=infra apply -var worker_count=3
```

If the cluster was deleted outside Terraform (`kind delete cluster`, Docker
reset), the state points at a cluster that no longer exists: delete that
environment's state, `infra/terraform.tfstate.d/local/`, then `apply` again.

### State

The state uses the **local backend**, on purpose: every environment is a
throwaway kind cluster on one machine, so there is nothing to share or lock.

- Locally, each workspace has its own state in
  `infra/terraform.tfstate.d/<env>/` (git-ignored: a state can contain
  credentials, here the cluster's client key).
- In CI, `apply` and `destroy` run in the same job: the state lives and dies
  with the runner.
- For a long-lived, shared environment (a real cloud cluster), move it to a
  remote backend with locking, e.g. S3 with native locking, GCS, AzureRM or
  HCP Terraform, then `terraform init -migrate-state`:

  ```hcl
  terraform {
    backend "s3" {
      bucket       = "tasks-terraform-state"
      key          = "tasks/terraform.tfstate"
      region       = "eu-west-3"
      use_lockfile = true
    }
  }
  ```

### Ephemeral environments in CI

Every pull request and every push to `develop` gets its own environment in
the `deploy` job: `terraform apply` in the `staging` workspace on the runner,
deploy the image built for that commit, smoke tests, then `terraform destroy`,
which runs as soon as `apply` has started, even when a step failed or the run
was cancelled. The destroy plan is
saved without being printed, then applied: the kind provider does not mark
the cluster's client key as sensitive, and a printed plan would put it in the
public job log. The `terraform` job
(`fmt -check`, `validate`, `plan`) must pass before, so unvalidated
infrastructure code is never applied. Each PR gets its own environment, and
a new push to the PR cancels the previous one.

## Deploy on Kubernetes

Manifests use **Kustomize** (built into `kubectl`): a `base` with every
resource, one overlay per environment.

```
k8s/
├── base/                      # environment-independent
│   ├── kustomization.yaml     # + generated ConfigMap: LOG_LEVEL, POSTGRES_DB/HOST/PORT
│   ├── api-deployment.yaml    # 2 replicas, probes, limits, hardened
│   ├── api-service.yaml       # ClusterIP :80 -> 8000
│   ├── api-pdb.yaml           # keeps >= 1 API pod during node drains
│   ├── postgres-statefulset.yaml
│   └── postgres-service.yaml  # headless
└── overlays/
    ├── local/                 # namespace tasks-local, LOG_LEVEL=DEBUG
    └── staging/               # namespace tasks-staging (CI)
```

**Prerequisites**: the cluster from [Infrastructure (Terraform)](#infrastructure-terraform),
Docker, `kubectl`, [kind](https://kind.sigs.k8s.io/) (`winget install
Kubernetes.kind`, `brew install kind`, or the release binary). On Windows run
the commands from Git Bash.

### Deploy locally

```bash
# 1. infrastructure (once)
terraform -chdir=infra init
terraform -chdir=infra workspace select -or-create local
terraform -chdir=infra apply
export KUBECONFIG=$(terraform -chdir=infra output -raw kubeconfig_path)

# 2. database credentials (once)
cp k8s/overlays/local/secrets.env.example k8s/overlays/local/secrets.env
# set POSTGRES_PASSWORD in secrets.env (URL-safe, e.g. `openssl rand -hex 16`)

# 3. build, load and deploy the current commit
sha=$(git rev-parse --short HEAD)
docker build --build-arg APP_VERSION=$sha -t tasks-api:$sha .
kind load docker-image tasks-api:$sha --name tasks-local
scripts/k8s-deploy.sh local tasks-api:$sha "$sha $(git log -1 --format=%s)"

kubectl -n tasks-local port-forward svc/tasks-api 8000:80 &
scripts/smoke-test.sh http://localhost:8000 $sha
```

The namespace enforces Pod Security `restricted`: a debug pod started with a
plain `kubectl run` is rejected. Give it a compliant security context, e.g.

```bash
kubectl -n tasks-local run curl --rm -it --restart=Never --image=curlimages/curl:8.11.1 \
  --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":100,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"curl","image":"curlimages/curl:8.11.1","stdin":true,"tty":true,"command":["sh"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
```

`scripts/k8s-deploy.sh <overlay> <image> <change-cause>` writes the per-deploy
values (image, `app.kubernetes.io/version` label, change-cause) into a
git-ignored `deploy-patch.yaml`, runs `kubectl apply -k` and waits for both
rollouts. It refuses images without a tag or tagged `latest`.

### Design choices

| Requirement | How |
|---|---|
| Config / secrets | ConfigMap `tasks-api-config-<hash>` (generated: a config change rolls the pods and is reverted by `rollout undo`, overlays merge their values in); Secret `tasks-db-<hash>` generated from the git-ignored `secrets.env`. `DATABASE_URL` is assembled in the pod from those values, so the password exists in one place. A new password gets a new Secret name, which rolls the pods. |
| Probes | `startupProbe` and `livenessProbe` on `/health/live` (no DB check: a DB outage does not restart the API), `readinessProbe` on `/health` (DB check: pods that can't reach the DB leave the Service and come back by themselves). DB connections time out after 3 s and `/health/live` is async, so an unreachable DB cannot starve the liveness probe. |
| Resources | API: requests 100m / 128Mi, limits 500m / 256Mi. Postgres: 100m / 256Mi, 500m / 512Mi. |
| Availability | 2 API replicas, `RollingUpdate` with `maxSurge: 1`, `maxUnavailable: 0` (a new pod must be Ready before an old one stops) and a 5 s `preStop` pause so a terminating pod keeps serving until kube-proxy has removed it: 0 failed out of ~11,700 requests per rollout under 4 concurrent clients (2 failed without the pause), soft anti-affinity across nodes, PodDisruptionBudget `minAvailable: 1`. |
| Security | Non-root (API UID 10001, Postgres UID 70), read-only root filesystem, no privilege escalation, all capabilities dropped, `RuntimeDefault` seccomp, no service-account token. Trivy's misconfig scan (CI `dependency-scan`) checks the manifests. |
| Startup with several replicas | Schema creation is serialized with a Postgres advisory lock, so replicas starting together on an empty DB don't race. |

### Traceability and rollback

The image is always tagged with the commit SHA (CI: full SHA from GHCR), the
pod carries it as `app.kubernetes.io/version`, `/health` and the `app_info`
metric report it, and each deploy records a change-cause:

```bash
kubectl -n tasks-local rollout history deployment/tasks-api
# REVISION  CHANGE-CAUSE
# 1         db79769 feat(k8s): add postgres statefulset with persistent volume
# 2         0e8d0b5 feat(k8s): add api deployment, service, pdb and smoke test script

kubectl -n tasks-local rollout undo deployment/tasks-api               # previous revision
kubectl -n tasks-local rollout undo deployment/tasks-api --to-revision=1
kubectl -n tasks-local get deploy tasks-api -o jsonpath='{.spec.template.spec.containers[0].image}'
```

After an `undo`, the next `scripts/k8s-deploy.sh` run re-applies the full
desired state, so the cluster never drifts from Git for long.

### Operations

```bash
kubectl -n tasks-local get pods,svc,pvc
kubectl -n tasks-local logs -l app.kubernetes.io/name=tasks-api --prefix -f   # JSON logs
kubectl -n tasks-local exec -it postgres-0 -- psql -U app -d tasks
```

**Changing the database password**: Postgres reads `POSTGRES_PASSWORD` only
when it initializes an empty volume; after that the password lives in the
database. A new value in `secrets.env` gives a new Secret (`tasks-db-<hash>`),
so the next deploy restarts `postgres-0` too: a short outage of the whole
app (API pods are NotReady until the database is back).

To keep the data, change it in the database, then redeploy right away
(between the two steps, running API pods cannot open *new* connections):

```bash
kubectl -n tasks-local exec postgres-0 -- psql -U app -d tasks -c "ALTER USER app PASSWORD '<new password>'"
# set the same value in k8s/overlays/local/secrets.env, then
scripts/k8s-deploy.sh local tasks-api:$sha "password rotation"
```

If you redeploy *without* the `ALTER USER`: the new API pod cannot
authenticate and crash-loops, the old pods keep serving (`maxUnavailable: 0`)
and the script fails after the 180 s rollout timeout. Nothing is lost: run
the `ALTER USER` then, and the rollout completes by itself.

If the data can be thrown away, delete the StatefulSet and its volume
instead and redeploy:

```bash
kubectl -n tasks-local delete statefulset postgres
kubectl -n tasks-local delete pvc data-postgres-0      # deletes all data
scripts/k8s-deploy.sh local tasks-api:$sha "password rotation"
```

### Destroy

```bash
# the app and its data only (namespace, quota and limits stay):
kubectl -n tasks-local delete deploy,sts,svc,pdb,cm,secret,pvc -l app.kubernetes.io/part-of=tasks
# the monitoring stack only (the volumes of Prometheus and Loki stay):
kubectl delete -k monitoring && helm -n monitoring uninstall alloy loki monitoring
# the whole environment (cluster included):
terraform -chdir=infra destroy
```

## Hybrid / multi-cloud

The design already separates what is the same everywhere (`k8s/base`) from
what depends on where it runs (`k8s/overlays/*`). Extending it:

- **One overlay per cluster**: `overlays/onprem`, `overlays/aws-eks`,
  `overlays/gcp-gke`, `overlays/azure-aks`. Each sets namespace, replica
  count, resource sizes, StorageClass and an Ingress / load balancer
  annotation for its provider. The base and the image stay identical, so the
  same commit SHA runs everywhere.
- **Database**: the in-cluster StatefulSet is for staging and demos. In the
  cloud, an overlay removes it and points `POSTGRES_HOST` at the provider's
  managed Postgres (RDS, Cloud SQL, Azure Database). The app only sees
  `DATABASE_URL`, so no code change. For a hybrid setup, one primary database
  with replicas in the other site, or one database per site with the app
  sharded by region.
- **Images**: one registry all clusters can pull from (GHCR today), or
  replication to each provider's registry (ECR, Artifact Registry, ACR) to
  avoid cross-cloud egress and a single point of failure.
- **Secrets**: instead of `secrets.env`, each cluster pulls them from its
  provider's secret manager or from Vault through External Secrets Operator,
  under the same Secret name.
- **Deployment**: a GitOps controller (Argo CD `ApplicationSet`) deploys the
  matching overlay to every registered cluster from Git; promotion is a
  commit. CI stays the same: build once, tag by SHA.
- **Traffic**: global DNS or a global load balancer (Route 53 / Cloud DNS
  health-checked records, Cloudflare) sends users to the closest healthy
  cluster and fails over when one is down.
- **Infrastructure**: Terraform (R5) with one module per provider behind the
  same interface (cluster, namespace, outputs: kubeconfig, registry, DB
  endpoint).

## Roadmap

- [x] Multi-stage Dockerfile, pinned base images, hash-locked dependencies
- [x] Kubernetes deployment (Kustomize, kind, CI staging)
- [x] Infrastructure as Code (Terraform: kind cluster, namespaces, Pod Security, quotas; ephemeral environment per PR)
- [x] Observability: Prometheus, Grafana dashboard, SLOs and alerts, Loki logs ([docs/observability.md](docs/observability.md))
- [x] Incident simulation and post-mortem ([runbook](docs/runbook.md), [timeline](docs/incident-timeline.md), [post-mortem](docs/postmortem.md))
