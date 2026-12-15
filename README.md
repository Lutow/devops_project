# Tasks API — DevOps project

A deliberately small REST API (FastAPI + PostgreSQL) used to practice the full
DevOps toolchain: CI/CD, security scanning, containerization, deployment,
monitoring and incident handling.

## Architecture

| Component | Tech | Role |
|-----------|------|------|
| `api` | Python 3.12, FastAPI, SQLAlchemy | REST API, `/health`, `/metrics` |
| `db`  | PostgreSQL 17 (container) | Persistence |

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
lint ──────────┐
test ──────────┼──> image (build → Trivy scan → push :<sha>) ──> deploy
dependency-scan┘     (PR: image passed as an artifact)          (PR preview / staging)
```

| Event | lint / test / scans / image build+scan | push image `:<sha>` | deploy + smoke tests |
|-------|:---:|:---:|:---:|
| PR into `develop` or `main` | ✅ | | ✅ PR preview (image from artifact) |
| push to `develop` (merged PR) | ✅ | ✅ | ✅ staging (image from GHCR) |
| push to `main` (release) | ✅ | ✅ | production: next iteration |

| Job | What | Fails the pipeline when |
|-----|------|-------------------------|
| `lint` | Ruff lint (incl. bandit security rules) + format check | any finding |
| `test` | Pytest + coverage, with a Postgres service container for the integration tests | a test fails or coverage < 80 % |
| `dependency-scan` | Trivy fs: dependencies, secrets, Dockerfile and Kubernetes manifest misconfig | a CRITICAL finding with a fix available |
| `image` | Build image, Trivy image scan; push to GHCR tagged with the full commit SHA (develop/main) or export it as a 1-day artifact (PR) | a CRITICAL finding with a fix available |
| `deploy` | Create a kind cluster, load the SHA image, `scripts/k8s-deploy.sh staging`, `scripts/smoke-test.sh` | rollout not complete in 180 s or a smoke test fails |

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

**PR preview and staging** are ephemeral Kubernetes clusters (kind) on the
GitHub runner, deployed with the same overlay and script as locally,
smoke-tested, and gone with the runner. Each PR gets its own; a new push
cancels the previous preview. The job summary shows the pods and the rollout
history.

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

**Prerequisites**: Docker, `kubectl`, [kind](https://kind.sigs.k8s.io/)
(`winget install Kubernetes.kind`, `brew install kind`, or the release
binary). On Windows run the scripts from Git Bash.

### Deploy locally

```bash
kind create cluster --name tasks
cp k8s/overlays/local/secrets.env.example k8s/overlays/local/secrets.env
# set POSTGRES_PASSWORD in secrets.env (URL-safe, e.g. `openssl rand -hex 16`)

sha=$(git rev-parse --short HEAD)
docker build --build-arg APP_VERSION=$sha -t tasks-api:$sha .
kind load docker-image tasks-api:$sha --name tasks
scripts/k8s-deploy.sh local tasks-api:$sha "$sha $(git log -1 --format=%s)"

kubectl -n tasks-local port-forward svc/tasks-api 8000:80 &
scripts/smoke-test.sh http://localhost:8000 $sha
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
kubectl delete namespace tasks-local        # the app and its data only
kind delete cluster --name tasks            # the whole cluster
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
- [ ] Prometheus + Grafana dashboards and alerts
- [ ] Incident simulation and post-mortem
