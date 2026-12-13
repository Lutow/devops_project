# Tasks API — DevOps project

A deliberately small REST API (FastAPI + PostgreSQL) used to practice the full
DevOps toolchain: CI/CD, security scanning, containerization, deployment,
monitoring and incident handling.

## Architecture

| Component | Tech | Role |
|-----------|------|------|
| `api` | Python 3.12, FastAPI, SQLAlchemy | REST API, `/health`, `/metrics` |
| `db`  | PostgreSQL 17 (container) | Persistence |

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
test ──────────┼──> image (build → Trivy scan → push :<sha>) ──> deploy-staging
dependency-scan┘                                               (develop only)
```

| Event | lint / test / scans / image build+scan | push image `:<sha>` | deploy staging |
|-------|:---:|:---:|:---:|
| PR into `develop` or `main` | ✅ | | |
| push to `develop` (merged PR) | ✅ | ✅ | ✅ |
| push to `main` (release) | ✅ | ✅ | production: next iteration |

| Job | What | Fails the pipeline when |
|-----|------|-------------------------|
| `lint` | Ruff lint (incl. bandit security rules) + format check | any finding |
| `test` | Pytest + coverage | a test fails or coverage < 80 % |
| `dependency-scan` | Trivy fs: dependencies, secrets, Dockerfile misconfig | a CRITICAL finding with a fix available |
| `image` | Build image, Trivy image scan, push to GHCR tagged with the full commit SHA | a CRITICAL finding with a fix available |
| `deploy-staging` | Pull the SHA image, start the stack with Compose, smoke-test `/health`, `/tasks`, `/metrics` | stack unhealthy or a smoke test fails |

- HIGH and CRITICAL findings are always printed in the job log (non-blocking
  report step); only fixable CRITICAL findings block.
- On pull requests (and manual runs on other branches) the image is built and
  scanned but **not pushed**, and nothing is deployed.
- Image tags are immutable: the pipeline never overwrites an existing SHA tag.
  Images live at `ghcr.io/<owner>/<repo>:<commit-sha>`.
- All third-party actions are pinned to a commit SHA (mutable tags can be
  hijacked, cf. the March 2026 trivy-action compromise, CVE-2026-33634).

**Staging (iteration 1)** is an ephemeral environment on the GitHub runner:
deployed, verified, then torn down. It will be replaced by a Kubernetes
deployment in the next iteration.

## Roadmap

- [x] Multi-stage Dockerfile, pinned base images, hash-locked dependencies
- [ ] Kubernetes deployment (Helm or manifests)
- [ ] Prometheus + Grafana dashboards and alerts
- [ ] Incident simulation and post-mortem
