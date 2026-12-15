# Architecture

How the pieces fit together and why. The commands to build it are in the
[README](../README.md#quick-start-rebuild-everything-from-scratch); this page
explains the design and states its limits.

## The system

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
                                        │
                                        ▼
   deploy job: terraform apply ──> kind cluster ──> kubectl apply -k ──> smoke tests ──> terraform destroy


   kind cluster "tasks-<env>"  (1 control plane + 2 workers, created by infra/)
  ┌──────────────────────────────────────────────────────────────────────────────────┐
  │ namespace tasks-<env>   (Pod Security "restricted", ResourceQuota, LimitRange)   │
  │                                                                                  │
  │   Service tasks-api :80 ──> Deployment tasks-api (2 pods, RollingUpdate)         │
  │                                   │ SQL                                          │
  │                                   ▼                                              │
  │   headless Service postgres ──> StatefulSet postgres-0 ── PVC (data survives)    │
  │                                                                                  │
  │ namespace monitoring    (installed by scripts/monitoring-deploy.sh)              │
  │                                                                                  │
  │   Prometheus ◄── ServiceMonitor ── /metrics of the API pods                      │
  │      │  └── rules ──> Alertmanager                                               │
  │      ▼                                                                           │
  │   Grafana ◄── Loki ◄── Alloy ◄── stdout (JSON logs) of every pod                 │
  └──────────────────────────────────────────────────────────────────────────────────┘
```

| Part | Technology | Where | Detail |
|---|---|---|---|
| Application | Python 3.12, FastAPI, SQLAlchemy | `app/` | REST API, `/health` (database check), `/health/live`, `/metrics`, one JSON log line per event with a `request_id` |
| Database | PostgreSQL 17 | `k8s/base/postgres-*.yaml` | one StatefulSet pod with a persistent volume |
| Image | multi-stage, non-root (UID 10001), digests and hashes pinned | `Dockerfile` | tagged with the commit SHA, never `latest` |
| Cluster and platform | Terraform, kind | `infra/` | cluster, namespaces, quota, limits, Pod Security; one workspace per environment |
| Deployment | Kustomize | `k8s/`, `scripts/k8s-deploy.sh` | base plus an overlay per environment; every deploy records its commit as the rollout change-cause |
| CI/CD | GitHub Actions | `.github/workflows/ci.yml` | blocking checks, image push to GHCR, ephemeral deploy |
| Observability | Prometheus, Alertmanager, Grafana, Loki, Alloy (Helm) | `monitoring/`, `scripts/monitoring-deploy.sh` | SLO-based alerts, dashboard as code, logs |

## Environments

| Environment | Cluster | Created by | Lifetime |
|---|---|---|---|
| `local` | kind `tasks-local` | you, with Terraform (workspace `local`) | until you destroy it |
| `staging` (CI) | kind `tasks-staging` on the runner | the `deploy` job, with Terraform (workspace `staging`) | one run: every pull request and every push to `develop` gets one, always destroyed at the end |
| production | not implemented | | a push to `main` builds and pushes the image; the deployment is the next iteration |

The same manifests and the same commit SHA run in both. Only the overlay
(namespace, log level) and the secret differ.

## How a change reaches a cluster

1. A feature branch is pushed and a pull request opened against `develop`. The
   rulesets require one approval from someone other than the last pusher.
2. CI runs lint, tests, the Trivy scans, the Terraform plan and the monitoring
   checks. A failing test or a fixable CRITICAL finding blocks the merge.
3. The image is built and scanned. On a pull request it is passed to the deploy
   job as an artifact and never pushed; after the merge it is pushed to GHCR
   under the commit SHA, which is never overwritten.
4. The deploy job creates a throwaway cluster, deploys that exact image, runs
   the smoke tests and destroys the cluster, even if a step failed.
5. A release is a pull request from `develop` to `main`, merge commit only.

## How a failure is seen and handled

- The API exposes request count by status and latency histograms. Prometheus
  scrapes them every 15 s through a `ServiceMonitor`.
- Recording rules compute the error ratio over 5 min, 30 min, 1 h and 6 h. The
  alerts are symptom-based: multi-window **burn rate** of the availability
  budget (99.5 % of requests not 5xx over 30 days), p95 latency above 500 ms, no
  Ready replica, database unreachable. They are unit-tested with `promtool`.
- Logs go to stdout as JSON, Alloy ships them to Loki, and Grafana queries both.
- Each alert links to its section in the [runbook](runbook.md). The
  [incident](incident-timeline.md) of 2026-12-15 went through this path end to
  end.

Details and thresholds: [observability.md](observability.md).

## Design decisions

| Decision | Why | Cost |
|---|---|---|
| kind clusters instead of a cloud provider | free, reproducible on any laptop and on a CI runner, fast to create and destroy | no real load balancer, no cloud storage, not a production target |
| One Terraform workspace per environment, local state | each environment is throwaway on one machine, nothing to share or lock; a wrong `destroy` cannot reach another environment | a shared long-lived environment needs a remote backend (S3 example in the README) |
| Infrastructure and application deployed separately | different lifecycles: the cluster is long-lived, the app changes on every commit | two steps instead of one |
| Kustomize instead of Helm for the app | built into `kubectl`, the manifests stay plain YAML and readable | no packaged, versioned release; Helm is used for third-party charts only |
| Liveness does not check the database, readiness does | a database outage must not restart healthy API pods, but must take them out of the Service | a fault the readiness probe cannot see (here: a changed schema) is only caught by the error-rate alert, see the [post-mortem](postmortem.md) |
| `maxUnavailable: 0`, 2 replicas, PodDisruptionBudget, `preStop` pause | a rollout never lowers capacity and drops no request | one more pod during a rollout |
| Alerts on symptoms, with a burn rate | they page for what users feel, and ignore short blips | detection takes about 3 minutes by design |
| Alloy instead of Promtail | Promtail is end of life | one collector pod, enough for a demo |
| Dashboards, rules and scrape config as code | reviewed in pull requests, rebuilt on an empty cluster by one script | edits made in the Grafana UI are lost on the next deploy |

## Security

- **No secret in Git**: the database password is generated at deploy time into a
  git-ignored `secrets.env` and becomes a Kubernetes Secret; the Grafana password
  is generated into a Secret by `monitoring-deploy.sh`. CI scans for secrets.
- **Image**: non-root, read-only root filesystem, no capabilities, no secret in
  any layer, base images pinned by digest, dependencies pinned with hashes.
- **Cluster**: Pod Security `restricted` on the application namespace, resource
  quota and default limits, no service-account token in the pods.
- **Pipeline**: scans dependencies, image, Dockerfile, manifests and Terraform;
  only fixable CRITICAL findings block. The kind provider does not mark the
  cluster's private key as sensitive, so the destroy plan is saved and applied
  without being printed.

## Hybrid and multi-cloud

The split between what is the same everywhere (`k8s/base`) and what depends on
the cluster (`k8s/overlays/*`, `infra/`) is what lets the design extend: see
[Hybrid / multi-cloud](../README.md#hybrid--multi-cloud) in the README for the
per-provider overlays, the managed database and the multi-cluster monitoring.

## Known limits

- **No production environment.** A merge to `main` builds and pushes the image;
  nothing deploys it.
- **One PostgreSQL instance, no backup.** The volume survives pod restarts, not
  the loss of the cluster.
- **Alertmanager has no receiver**: alerts are visible in the UIs, nobody is
  notified.
- **Schema changes are not versioned** (the application only creates missing
  tables): the root cause of the incident, with actions in the
  [post-mortem](postmortem.md#actions).
- **The ephemeral CI environment deploys the app only**; the monitoring stack is
  checked statically in CI and verified end to end on a real cluster.
