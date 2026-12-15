# Observability

Metrics, dashboard, alerts, SLOs and centralized logs of the Tasks API. The
configuration is in [`monitoring/`](../monitoring); everything is deployed by
one script and nothing is configured by hand in a UI.

```
 tasks-api pods ── /metrics every 15 s ──> Prometheus ── rules ──> Alertmanager
 (namespace tasks-<env>)   (ServiceMonitor)     │  ▲                 (alerts UI)
        │                                       │  └─ recording rules + alerts
        │ stdout, one JSON object per line      ▼     (PrometheusRule, promtool-tested)
        ▼                                    Grafana  ◄── dashboard (ConfigMap, from Git)
      Alloy ── push ──> Loki ───────────────────┘
   (log collector)    (7 days, PVC)       Prometheus and Loki are its two datasources
```

| Component | Chart (pinned) | Role |
|---|---|---|
| Prometheus, Alertmanager, Grafana, kube-state-metrics, node-exporter | `kube-prometheus-stack` 96.2.2 | metrics, rules, alerts, dashboards, cluster metrics |
| Loki | `loki` 7.7.0, single-binary mode | log storage and queries (LogQL) |
| Alloy | `alloy` 1.17.0 | collects every pod's logs and pushes them to Loki (replaces Promtail, end-of-life) |

## Deploy and open the UIs

Prerequisites: a cluster with the app deployed (see the README: Terraform, then
`scripts/k8s-deploy.sh`), [Helm](https://helm.sh/docs/intro/install/)
(`winget install Helm.Helm`, `brew install helm`), `kubectl`.

```bash
export KUBECONFIG=$(terraform -chdir=infra output -raw kubeconfig_path)
scripts/monitoring-deploy.sh           # ~5 min; idempotent, run it again after editing monitoring/
```

The Grafana admin password is generated on the first run and stored in the
cluster (Secret `grafana-admin`), never in Git:

```bash
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80 &
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
# http://localhost:3000, user admin -> dashboard "Tasks API: service overview"

kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090 &    # http://localhost:9090/alerts
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093 &  # http://localhost:9093
```

Dashboards and alerts need requests to show anything:

```bash
kubectl -n tasks-local port-forward svc/tasks-api 8000:80 &
scripts/generate-traffic.sh http://localhost:8000 300 4     # 5 minutes, 4 workers
```

## Metrics

The API exposes the metrics listed in the README (`http_requests_total`,
`http_request_duration_seconds`, `app_database_up`, ...). A `ServiceMonitor`
([`monitoring/servicemonitor/tasks-api.yaml`](../monitoring/servicemonitor/tasks-api.yaml))
makes the Prometheus Operator scrape every pod behind a Service labelled
`app.kubernetes.io/name=tasks-api`, in any namespace. It lives in `monitoring/`
and not in `k8s/base` so that the app still deploys on clusters without the
Prometheus CRDs (CI preview, a bare kind cluster).

The `path` label is the route template (`/tasks/{task_id}`), so cardinality stays
bounded however many tasks exist.

## Service level objectives

An **API request** is any request except the Kubernetes probes (`/health`,
`/health/live`) and the Prometheus scrape (`/metrics`): their traffic says
nothing about what users experience, and a failing readiness probe must not
consume the error budget.

| SLO | SLI (what is measured) | Target | Window |
|---|---|---|---|
| **Availability** | share of API requests that are **not 5xx** (4xx are the client's errors) | **99.5 %** | 30 days |
| **Latency** | share of API requests answered **within 500 ms** | **95 %** | 30 days |

The availability error budget is 0.5 % of requests: with 100 000 requests in a
month, 500 may fail. The dashboard shows the SLI and the budget left over the
time range it displays; the recording rules in
[`monitoring/alerts/tasks-api-rules.yaml`](../monitoring/alerts/tasks-api-rules.yaml)
(`tasks_api:http_error_ratio:rate5m`, `...:rate30m`, `...:rate1h`, `...:rate6h`,
`tasks_api:http_request_duration_seconds:p95_5m`) are what the alerts use.

**Known limit.** The SLIs are measured by the application. A request that never
reaches a pod (no Ready endpoint behind the Service) leaves no trace in the
application's own metrics. That case is covered by the `TasksAPIUnavailable`
alert, which reads the Deployment from kube-state-metrics. A blackbox probe
from outside (Prometheus blackbox exporter, or a managed uptime check) would
measure it directly and is the natural next step.

## Alerts

All alerts describe what users feel (errors, slowness, no service) and link to
a runbook section ([`docs/runbook.md`](runbook.md)). The thresholds follow from
the availability SLO and the multi-window burn-rate method of the Google SRE
Workbook: a long window proves the problem is sustained, a short one that it is
still going on.

| Alert | Severity | Fires when | Why this threshold |
|---|---|---|---|
| `TasksAPIErrorBudgetFastBurn` | critical (page) | 5xx ratio > **7.2 %** over both 5 min and 1 h, for 2 min | 14.4 x the budget rate: 2 % of the monthly budget gone in one hour |
| `TasksAPIErrorBudgetSlowBurn` | warning (ticket) | 5xx ratio > **3 %** over both 30 min and 6 h, for 15 min | 6 x the budget rate: budget exhausted in about five days |
| `TasksAPIHighLatency` | warning | p95 latency > **500 ms** for 5 min | the latency SLO threshold |
| `TasksAPIUnavailable` | critical (page) | **no Ready replica** of the `tasks-api` Deployment for 1 min | every request fails; invisible to the app's own metrics |
| `TasksDatabaseUnreachable` | warning | **every** pod reports `app_database_up = 0` for 2 min | names the likely cause of the previous one |

Runbook sections these alerts point to: *High error rate (5xx)*, *High
latency*, *API unavailable*, *Database unreachable*.

**Tested twice.**

- 14 unit tests with `promtool test rules`
  ([`monitoring/alerts/tests/`](../monitoring/alerts/tests/tasks-api.test.yaml)),
  run in CI by the `monitoring` job: each alert fires on synthetic series and
  stays quiet on the cases that must not page (a 5-minute error spike after a
  healthy hour, a steady 1 % error rate, failing probes only, one pod out of two
  losing the database, no traffic at all).
  Run them yourself with `scripts/check-monitoring.sh`.
- A drill on a kind cluster, traffic running, PostgreSQL stopped
  (`kubectl -n tasks-local scale statefulset/postgres --replicas=0`):
  `TasksAPIUnavailable` fired **107 s** later and `TasksDatabaseUnreachable`
  after **169 s** (the pods are unready within seconds, the alert's own `for`
  adds the rest). Restoring PostgreSQL resolved both.

**Notifications.** Alertmanager keeps the chart's default routing (a `null`
receiver plus the `Watchdog` heartbeat), so alerts are visible in the
Alertmanager and Prometheus UIs and in Grafana, not sent anywhere. A real
receiver (Slack, PagerDuty, e-mail) needs a webhook URL or token: it goes in a
Kubernetes Secret referenced by the Alertmanager configuration, never in Git.

On a freshly created kind cluster the chart's own default alerts
(`KubeAPIErrorBudgetBurn`, ...) can sit in `pending` for a while; they are not
ours.

## Dashboard

*Tasks API: service overview*, provisioned from
[`monitoring/dashboards/tasks-api.json`](../monitoring/dashboards/tasks-api.json)
by the Grafana sidecar (a ConfigMap labelled `grafana_dashboard=1`), so it is
versioned and reviewed like code. Edits made in the UI are lost on the next
deploy: change the JSON.

| Row | Shows |
|---|---|
| Top | availability SLI and error budget left, share of requests under 500 ms, p95 latency, requests/s, 5xx ratio, available replicas, database up/down, firing alerts |
| Traffic and errors | requests/s by status; 5xx ratio against the 7.2 % and 3 % burn thresholds |
| Latency | p50 / p95 / p99 against the 500 ms SLO; requests/s by route |
| Pods | CPU, memory and restarts per pod |
| Logs | log volume by level, errors and warnings, failed requests (Loki) |

## Centralized logs

The API writes one JSON object per line to stdout (see the README). Alloy
collects the logs of every pod and pushes them to Loki, which keeps them for 7
days. Each stream has these labels: `namespace`, `pod`, `container`, `app`
(`tasks-api`, `postgres`, ...) and, for the API, `level`. Everything else
(`status_code`, `route`, `duration_ms`, `request_id`, ...) stays in the log line
and is read with `| json`: labels are kept few on purpose, because every label
combination is a stream Loki must index.

Open them in Grafana: **Explore**, datasource **Loki**. Every query below was
run against the cluster.

| Question | LogQL |
|---|---|
| Everything the API logs | `{app="tasks-api"}` |
| Errors and warnings | `{app="tasks-api", level=~"ERROR\|WARNING"}` |
| Failed requests (5xx) | `{app="tasks-api"} \|= "request completed" \| json \| status_code >= 500` |
| Slow requests (over 500 ms) | `{app="tasks-api"} \|= "request completed" \| json \| duration_ms > 500` |
| Follow one request end to end | `{app="tasks-api"} \| json \| request_id="<id>"` (the id is returned in the `X-Request-ID` header) |
| Writes to `/tasks` only | `{app="tasks-api"} \|= "request completed" \| json \| method="POST" \| route="/tasks"` |
| Database health check failures | `{app="tasks-api"} \|= "health check failed"` |
| PostgreSQL errors | `{app="postgres"} \|~ "(?i)error\|fatal"` |
| 5xx per second, from logs | `sum(rate({app="tasks-api"} \|= "request completed" \| json \| status_code >= 500 [5m]))` |
| Requests per route, from logs | `sum by (route) (count_over_time({app="tasks-api"} \|= "request completed" \| json [5m]))` |
| p95 latency per route (ms), from logs | `quantile_over_time(0.95, {app="tasks-api"} \|= "request completed" \| json \| unwrap duration_ms [5m]) by (route)` |
| Log volume by level | `sum by (level) (count_over_time({app="tasks-api"}[1m]))` |

Notes: after `| json`, the log's own `level` field appears as `level_extracted`
(the `level` label already exists). A `by (...)` clause on `quantile_over_time`
is required: without it Loki returns one series per distinct log line and stops
at 500.

## Choices and limits

- **Everything is code.** Alert rules are a `PrometheusRule`, scraping a
  `ServiceMonitor`, the dashboard a ConfigMap, the stack three pinned Helm
  charts with their values in Git. `scripts/monitoring-deploy.sh` rebuilds all of
  it on an empty cluster.
- **Sized for a demo.** Loki runs as one pod on a 5 Gi volume and Prometheus
  keeps 15 days on 5 Gi. Production would use object storage for Loki (S3, GCS),
  its simple-scalable mode, and long-term metric storage (Thanos, Mimir).
- **One collector pod.** Alloy tails pods through the Kubernetes API. On a large
  cluster, run it as a DaemonSet reading `/var/log/pods` on each node.
- **Not in the CI deploy.** The ephemeral CI environment deploys and tests the
  app only; the `monitoring` job checks the monitoring configuration statically
  (rules, dashboard, charts). The full stack is verified on a real cluster.
- **Hybrid or multi-cloud.** Nothing here depends on kind: the same charts and
  values run on any cluster. With several clusters, each runs its own Prometheus
  and Alloy, and a central Grafana / Loki / Thanos receives them.
