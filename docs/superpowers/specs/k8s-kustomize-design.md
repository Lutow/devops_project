# R4 — Kubernetes deployment with Kustomize (design)

Date: 2026-12-15 · Status: approved

## Intent

Run the Tasks API and its PostgreSQL database on Kubernetes, meeting project
requirement R4: Deployment, Service, ConfigMap, Secret, liveness/readiness
probes, requests/limits, ≥ 2 replicas with rolling update, image tag traceable
to the commit, usable rollout history, and a README section on hybrid /
multi-cloud. The manifests must also be the base that R5 (Terraform +
ephemeral environment) and R6 (Prometheus scraping) build on.

## Goals

- `k8s/` deployable with plain `kubectl apply -k` (Kustomize is built into kubectl).
- Works on a local **kind** cluster and on a kind cluster inside the GitHub runner.
- CI deploys every pull request (PR preview, image passed as an artifact) and
  every push to `develop` (staging, image from GHCR) to that cluster, image tagged by commit SHA,
  and smoke-tests it (replaces the current Docker Compose `deploy-staging` job).
- No secret committed: secret values come from a git-ignored file locally and
  are generated at deploy time in CI.

## Non-goals (later requirements or bonus)

- Terraform-managed cluster and namespace (R5). Until then the namespace is
  created by the deploy step.
- Ingress / external exposure: access via `kubectl port-forward`.
- HPA, NetworkPolicy, canary, GitOps, Sealed Secrets (bonus, later).
- Production on a cloud provider: only described in the README.

## Anti-goals

- Trivy's misconfig scan (already in `dependency-scan`, it scans K8s YAML)
  must not turn red because of the manifests.
- Nothing that requires extra tools beyond Docker, kind and kubectl.

## Approaches considered

| Approach | Trade-off | Decision |
|---|---|---|
| **Kustomize** (base + overlays) | Plain K8s YAML, readable, no extra tool; history via `kubectl rollout history` | **Chosen** by the team |
| Helm chart | Templating, `helm history/rollback`; extra tool, less readable templates | Rejected |
| Flat manifests | Simplest, but per-environment values (namespace, image) need copy-paste or sed | Rejected |

Cluster: **kind** (runs locally and on the CI runner; Terraform can create it
in R5 with the `tehcyx/kind` provider). Database: hand-written Postgres
StatefulSet (Bitnami chart no longer a viable free option).

## Layout

```
k8s/
├── base/
│   ├── kustomization.yaml
│   ├── api-deployment.yaml      # Deployment tasks-api
│   ├── api-service.yaml         # ClusterIP :80 -> 8000
│   ├── api-configmap.yaml       # LOG_LEVEL, POSTGRES_DB, DB host/port
│   ├── postgres-statefulset.yaml
│   └── postgres-service.yaml    # headless Service "postgres"
└── overlays/
    ├── local/                   # namespace tasks-local, image tasks-api:local
    │   ├── kustomization.yaml
    │   └── secrets.env.example  # copied to secrets.env (git-ignored)
    └── staging/                 # namespace tasks-staging, image set by CI to :<sha>
        └── kustomization.yaml
```

## Key design decisions

**Config & secrets.** ConfigMap holds non-sensitive values (`LOG_LEVEL`,
`POSTGRES_DB`, `POSTGRES_HOST`, `POSTGRES_PORT`). A Secret holds
`POSTGRES_USER` and `POSTGRES_PASSWORD`, produced by a Kustomize
`secretGenerator` from `secrets.env` (git-ignored; `.example` committed). In
CI the file is written with a random password (`openssl rand -hex 16`) before
`kubectl apply`. The API's `DATABASE_URL` is assembled in the Deployment with
Kubernetes dependent env vars:
`postgresql+psycopg://$(POSTGRES_USER):$(POSTGRES_PASSWORD)@$(POSTGRES_HOST):$(POSTGRES_PORT)/$(POSTGRES_DB)`
so the password lives in exactly one place (password must stay URL-safe:
hex is). The generator's hash suffix makes a password change roll the pods.

**API Deployment.**
- `replicas: 2`, `strategy: RollingUpdate` with `maxSurge: 1`, `maxUnavailable: 0`
  (zero-downtime), `revisionHistoryLimit: 10`, `minReadySeconds: 5`.
- Probes: `startupProbe` on `/health/live` (period 2 s × 30, covers the
  app's up-to-20 s DB wait); `livenessProbe` on `/health/live` (no DB check,
  so a DB outage does not restart API pods); `readinessProbe` on `/health`
  (DB check: pods leave the Service when the DB is unreachable).
- Resources: requests `cpu 100m / memory 128Mi`, limits `cpu 500m / memory 256Mi`
  (to be revisited with real metrics in R6).
- Security context: `runAsNonRoot`, UID/GID 10001 (matches the image),
  `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, drop ALL
  capabilities, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`,
  `emptyDir` on `/tmp`.
- Soft pod anti-affinity on hostname so replicas spread when nodes allow.
- Pod annotations `prometheus.io/scrape|port|path` prepared for R6.

**Postgres StatefulSet.** 1 replica, same pinned image as Compose
(`postgres:17.12-alpine3.25@sha256:…`), `volumeClaimTemplates` 1Gi (kind's
default `standard` StorageClass), `PGDATA` in a subdirectory, `pg_isready`
liveness/readiness probes, runs as UID 70 (postgres user in the alpine
image), requests/limits, headless Service `postgres`.

**Traceability.**
- Image is always `ghcr.io/<owner>/<repo>/tasks-api:<full-sha>` (locally
  `tasks-api:<short-sha>`), never `latest`. `kubectl` has no
  `kustomize edit`, so a script `scripts/k8s-deploy.sh <overlay> <image>
  <change-cause>` writes a git-ignored strategic-merge patch
  `k8s/overlays/<overlay>/deploy-patch.yaml` (image, `version` label,
  `kubernetes.io/change-cause` annotation) that each overlay lists in
  `patches`, then runs `kubectl apply -k` and `kubectl rollout status`.
  CI and local use the same script, so one apply = one revision.
- `kubectl rollout history deployment/tasks-api` lists one revision per
  deployed commit with its change-cause; `kubectl rollout undo` works.
- Labels `app.kubernetes.io/{name,component,part-of,version}`; `version` = SHA.
- `/health` already returns the SHA, the smoke test checks it.

**CI (`deploy` job, replaces the Compose `deploy-staging`).** On every PR (image from the `image` job artifact, never pushed) and on push to `develop` (image pulled from GHCR):
create a kind cluster on the runner (pinned `helm/kind-action` by SHA, pinned
kind node image) → `docker pull` the SHA image from GHCR and `kind load` it
(no image pull secret needed in the cluster) → write `secrets.env` →
`scripts/k8s-deploy.sh staging <image> <change-cause>` →
port-forward + the smoke tests (moved from inline CI to `scripts/smoke-test.sh`)
→ dump `kubectl get/describe/logs` on failure. The cluster disappears with
the runner. R5 will replace the cluster-creation step with Terraform.

**Local run (README).** `kind create cluster --name tasks` → `docker build
--build-arg APP_VERSION=<sha> -t tasks-api:<short-sha> .` → `kind load
docker-image` → copy `secrets.env.example` →
`scripts/k8s-deploy.sh local tasks-api:<short-sha> "<sha> <subject>"` →
`kubectl -n tasks-local port-forward svc/tasks-api 8000:80`.
Note: Postgres reads `POSTGRES_PASSWORD` only on first init; changing it
later requires deleting the PVC (documented in README).

**README additions.** Kubernetes section (layout, how to deploy, rollout
history/undo commands, destroy with `kind delete cluster`) and a
"Hybrid / multi-cloud" section: same base, one overlay per cluster
(on-prem / EKS / GKE / AKS), managed Postgres per cloud swapped in via overlay,
image registry reachable from all clusters, GitOps (Argo CD
ApplicationSet) to fan out, global DNS / load balancer in front.

## Left to the builder

Exact probe timings beyond those above, label/annotation formatting,
smoke-test wiring through port-forward, kind node image version (pin a
digest), whether to add a PodDisruptionBudget (cheap, recommended).

## Open on the user's machine

kind is not installed: `winget install Kubernetes.kind` (or `choco install kind`).
