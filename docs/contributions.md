# Individual contributions

Three members. Each paragraph says what the member built and owns; the pull
requests and commits behind it are in the repository history (`git log
--author=<handle>`, and the merged pull requests on GitHub). Every change went
through a pull request into `develop` and was approved by a member other than
its author.

## Lutow

Owner of the repository and of the application and delivery foundations. Wrote
the FastAPI Tasks API with its PostgreSQL storage, `/health`, `/metrics` and
structured JSON logs (PR #1, R2 application constraints), the multi-stage
non-root Dockerfile and the `docker compose` stack (PR #2, R3), the first CI/CD
pipeline with the lint, test and Trivy stages, the immutable SHA-tagged image
pushed to GHCR and the staging deploy (PR #3, R2), the README sections on the
API, the branching model, the image hardening and the pipeline (PR #4, R1, R8),
and the fix that moved the image to its own GHCR package (PR #6). Reviewed the
Kubernetes (PR #5) and Terraform (PR #7) pull requests.

## GorgorQ

Owner of the platform: Kubernetes and infrastructure as code. Wrote the
Kustomize manifests (Deployment with probes, limits, two replicas and a rolling
update, Service, PodDisruptionBudget, PostgreSQL StatefulSet, overlays), the
deploy script that records the commit as the rollout change-cause and the smoke
tests, with the README design and hybrid / multi-cloud sections (PR #5, R4); the
Terraform code that provisions the kind cluster, namespaces, Pod Security,
quotas and limits, one workspace per environment, the documented state approach
and the ephemeral environment created and destroyed by the pipeline (PR #7, R5);
the startup robustness fixes of the application (fail fast on an unreachable
database, schema creation serialized across replicas). Approved the application,
Docker, CI and documentation pull requests (#1 to #4, #6) and the observability
and incident ones (#8, #9).

## Rowuni

Owner of observability, incident handling and the final documentation. Built the
monitoring stack (Prometheus, Alertmanager, Grafana, Loki and Alloy, deployed by
one script with pinned Helm charts), the SLOs, the recording rules and the five
symptom-based alerts with their 14 `promtool` unit tests, the Grafana dashboard
as code, the LogQL queries and the `monitoring` CI job (PR #8, R6). Injected a
real fault on the cluster, handled it from the alert to the all-clear and wrote
the runbook, the incident timeline and the blameless post-mortem (PR #9, R7).
Wrote the architecture document, the README quick start and replayed the whole
build from a fresh clone to check it (R8). Reviewed the Terraform pull request
and found that its CI job did not fail on a pipe error (fixed before the merge).
