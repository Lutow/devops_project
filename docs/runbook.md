# Runbook

What to do when an alert fires or the API misbehaves. Each section matches an
alert (its `runbook_url` points here, see
[`monitoring/alerts/tasks-api-rules.yaml`](../monitoring/alerts/tasks-api-rules.yaml)),
and the diagnosis queries, the rollback, the scaling and the fix of the real
incident were run against the local kind cluster. The failure modes that were
not reproduced (image pull error, unschedulable pod, damaged volume) rely on
standard `kubectl` behaviour. The thresholds and the SLOs behind the alerts are
explained in [observability.md](observability.md);
a real incident handled with this runbook is written up in
[incident-timeline.md](incident-timeline.md) and [postmortem.md](postmortem.md).

## Before you start

```bash
export KUBECONFIG=$(terraform -chdir=infra output -raw kubeconfig_path)
NS=tasks-local                         # tasks-staging for the other environment

kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090 &   # http://localhost:9090/alerts
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80 &                  # dashboard "Tasks API: service overview"
kubectl -n $NS port-forward svc/tasks-api 8000:80 &                                  # the API itself
```

The Grafana password and the Loki queries are in
[observability.md](observability.md#deploy-and-open-the-uis).

**First two minutes, whatever the alert:**

```bash
kubectl -n $NS get pods -o wide                 # Ready? restarts? which node?
kubectl -n $NS rollout history deployment/tasks-api | tail -n 3    # was there a deploy just before?
curl -s localhost:8000/health                   # {"status":"ok","database":"ok","version":"<sha>"}
```

| What you see | Go to |
|---|---|
| `TasksAPIErrorBudgetFastBurn` / `SlowBurn`, or users report errors | [High error rate (5xx)](#high-error-rate-5xx) |
| `TasksAPIHighLatency`, or the dashboard's p95 is above 500 ms | [High latency](#high-latency) |
| `TasksAPIUnavailable`, or no pod is Ready | [API unavailable](#api-unavailable) |
| `TasksDatabaseUnreachable`, or `/health` returns 503 | [Database unreachable](#database-unreachable) |
| The last deploy made things worse | [Roll back a release](#roll-back-a-release) |

Severity: **critical** alerts (`FastBurn`, `Unavailable`) page someone now;
**warning** ones are handled within the working day. Write down what you do and
when (UTC) while you do it: the post-mortem timeline is built from these notes
and from the alert's own `activeAt`.

## High error rate (5xx)

**Alerts:** `TasksAPIErrorBudgetFastBurn` (critical: more than 7.2 % of requests
fail over 5 min and 1 h) and `TasksAPIErrorBudgetSlowBurn` (warning: more than
3 % over 30 min and 6 h).
**Impact:** requests fail while the pods still look healthy. At the fast-burn
rate the monthly 99.5 % budget is gone in about two days.

**Diagnose**

1. *Which routes fail, with which status?* In Prometheus:
   ```promql
   sum by (method, path, status) (rate(http_requests_total{status=~"5..", path!~"/health.*|/metrics"}[5m]))
   ```
   One route or all of them? The dashboard rows *Traffic and errors* and *Logs*
   show the same.
2. *Is the platform healthy?* `curl -s localhost:8000/health` and
   `kubectl -n $NS get pods`. Pods Ready and `/health` ok while requests fail
   means the problem is **inside the request path** (a code defect, a data or
   schema problem), not an infrastructure failure: the probes cannot see it.
3. *What is the error?* In Grafana (Explore, Loki) or with `kubectl`:
   ```logql
   {app="tasks-api", level="ERROR"}
   ```
   ```bash
   kubectl -n $NS logs -l app.kubernetes.io/name=tasks-api --prefix --since=10m | grep -i error | head
   ```
   Take one `request_id` from a failed request and follow it:
   `{app="tasks-api"} | json | request_id="<id>"`. A stack trace ending in a
   `psycopg.errors` / `sqlalchemy.exc` error is a database problem; anything else
   is the code.
4. *When did it start, and what changed?* Compare the first failing minute (the
   dashboard, or the alert's `activeAt`) with `kubectl rollout history` and with
   whatever was done to the database.

**Mitigate**

| Cause | Action |
|---|---|
| Started with a deploy | [Roll back the release](#roll-back-a-release). Investigate afterwards. |
| Database schema or data changed behind the app's back (error such as `column ... does not exist`, `relation ... does not exist`, `permission denied`). **This is what happened in the [real incident](incident-timeline.md)**: probes green, no deploy, every data route failing. | Undo the change in PostgreSQL, from `postgres-0`: `kubectl -n $NS exec -it postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'`, then `\d tasks` to see the current shape against [`app/models.py`](../app/models.py). The fix is the inverse statement (`ALTER TABLE ... RENAME COLUMN ... TO ...`), never a restart: restarting the pods does not change the schema. |
| Errors come from the database being slow or saturated (timeouts, "too many connections") | See [High latency](#high-latency) and [Database unreachable](#database-unreachable). |
| Nothing obvious, and no deploy | Restart one pod to check it is not a stuck process (`kubectl -n $NS delete pod <pod>`); if the error stays, escalate with the logs and the `request_id`s collected. |

**Verify**

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST localhost:8000/tasks -H 'content-type: application/json' -d '{"title":"check"}'   # 201
scripts/smoke-test.sh http://localhost:8000
```

**Expect `SlowBurn` after the fix.** `FastBurn` clears within minutes, but
`TasksAPIErrorBudgetSlowBurn` looks at 30 min and 6 h: if the failures lasted
long enough to cross 3 % in both, it still fires up to 15 min after the fix
(in the [real incident](incident-timeline.md) it fired 12 min after) and resolves
by itself when the 30 min window clears. It is a warning: note it, do not
reopen the incident.

In Prometheus, `tasks_api:http_error_ratio:rate5m` falls back to 0 within one
5-minute window and the alert resolves as soon as that short window is under
7.2 % (the 1 h window stays high for an hour, but the alert needs both). Watch
the dashboard for 10 minutes before closing.

## High latency

**Alert:** `TasksAPIHighLatency` (warning: p95 above 500 ms for 5 min).
**Impact:** the API answers but slowly; at some point clients time out and it
becomes an error-rate incident.

**Diagnose**

1. *All routes or one?*
   ```promql
   histogram_quantile(0.95, sum by (le, path) (rate(http_request_duration_seconds_bucket{path!~"/health.*|/metrics"}[5m])))
   ```
2. *Is it load?* The dashboard's requests per second against the usual level,
   or `sum(rate(http_requests_total[5m]))`. In-flight requests:
   `sum(http_requests_in_progress)`.
3. *Is a pod starved?* CPU throttling and memory per pod are on the dashboard
   (row *Pods*); `kubectl -n $NS top pods` needs metrics-server, which the kind
   cluster does not have, so use
   `rate(container_cpu_cfs_throttled_periods_total{namespace="tasks-local",container="api"}[5m])`.
   A pod pinned at its 500 m CPU limit is the sign.
4. *Is it the database?* Slow queries and blocking sessions:
   ```bash
   kubectl -n $NS exec postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "select pid, now()-query_start as running, state, wait_event_type, left(query,80) from pg_stat_activity where state <> '"'"'idle'"'"' order by running desc"'
   ```
5. *Slow requests in the logs:*
   `{app="tasks-api"} |= "request completed" | json | duration_ms > 500`.

**Mitigate**

| Cause | Action |
|---|---|
| More traffic than 2 pods can serve | `kubectl -n $NS scale deployment/tasks-api --replicas=4` (the quota allows 20 pods; each pod requests 100 m CPU). The next `scripts/k8s-deploy.sh` brings the replica count back to what Git says, so change `replicas` in the manifest too if the load is permanent. |
| A single slow or blocked query | Cancel it: `select pg_cancel_backend(<pid>)` (`pg_terminate_backend` if it ignores that). |
| Started with a deploy | [Roll back the release](#roll-back-a-release). |
| One pod much slower than the others | Delete that pod; the Deployment replaces it. |

**Verify:** the p95 stat on the dashboard is back under 500 ms and the alert
resolves after its 5 min window.

## API unavailable

**Alert:** `TasksAPIUnavailable` (critical: no Ready replica for 1 min).
**Impact:** total outage, every request fails (connection refused or 503 from
the Service). The application's own metrics cannot show it, because no request
reaches a pod: this alert reads the Deployment itself.

**Diagnose**

```bash
kubectl -n $NS get pods -o wide
kubectl -n $NS describe deployment tasks-api | sed -n '/Conditions/,/Events/p;/Events/,$p'
kubectl -n $NS get events --sort-by=.lastTimestamp | tail -n 15
```

| Pod state | Meaning | Action |
|---|---|---|
| `Running` but `0/1` Ready | readiness (`/health`) fails: the database is unreachable | [Database unreachable](#database-unreachable) |
| `CrashLoopBackOff` | the container exits; `kubectl -n $NS logs <pod> --previous` | after a deploy: [Roll back](#roll-back-a-release). Otherwise read the error (bad configuration, wrong DB password). |
| `ImagePullBackOff` / `ErrImagePull` | image or tag not found, registry unreachable | check the tag in `kubectl -n $NS get deploy tasks-api -o jsonpath='{.spec.template.spec.containers[0].image}'`, then [roll back](#roll-back-a-release) |
| `Pending` | cannot be scheduled: `kubectl -n $NS describe pod <pod>`, the event says why (quota `exceeded quota`, no node with enough CPU, volume not bound) | free resources or raise the quota (`infra/`, then `terraform apply`) |
| no pod at all | the Deployment was deleted or scaled to 0 | `kubectl -n $NS get deploy tasks-api`; scale back with `kubectl -n $NS scale deployment/tasks-api --replicas=2`, or redeploy with `scripts/k8s-deploy.sh` |

**Verify:** `kubectl -n $NS get pods` shows every pod `1/1`, `curl -s localhost:8000/health`
answers, `scripts/smoke-test.sh http://localhost:8000` passes. The alert resolves
about a minute after a replica is Ready.

## Database unreachable

**Alert:** `TasksDatabaseUnreachable` (warning: every API pod reports
`app_database_up = 0` for 2 min). Readiness fails at the same moment, so
`TasksAPIUnavailable` follows (it fired about a minute before this one in the
drill, see [observability.md](observability.md#alerts)).
**Impact:** total outage of the API; **no data is lost**, it lives on a
PersistentVolumeClaim that survives pod restarts.

**Diagnose**

```bash
kubectl -n $NS get statefulset,pods,pvc -l app.kubernetes.io/part-of=tasks
kubectl -n $NS logs postgres-0 --tail=30
kubectl -n $NS logs -l app.kubernetes.io/name=tasks-api --prefix --tail=5 | grep -i "database\|password\|connect"
```

| What you find | Cause | Action |
|---|---|---|
| StatefulSet `0/0`, no `postgres-0` | scaled to zero (maintenance, or by mistake) | `kubectl -n $NS scale statefulset/postgres --replicas=1` |
| `postgres-0` `Pending`, PVC `Pending` | volume cannot be provisioned or bound | `kubectl -n $NS describe pvc data-postgres-0` and the events |
| `postgres-0` in `CrashLoopBackOff` | PostgreSQL does not start: `kubectl -n $NS logs postgres-0 --previous` (corrupted data directory, disk full, wrong permissions) | fix the cause shown; **do not delete the PVC**, it holds the data |
| `postgres-0` Ready, API logs `password authentication failed` | the Secret and the password stored in the database differ (a rotation done halfway) | follow *Changing the database password* in the [README](../README.md#operations): `ALTER USER` to the value the Secret holds, which is the source of truth |
| `postgres-0` Ready, API logs `could not translate host name "postgres"` or connection timeouts | the Service or the network is broken | `kubectl -n $NS get svc postgres`, then `kubectl -n $NS get endpointslices -l kubernetes.io/service-name=postgres` (an empty ENDPOINTS column means no Ready postgres pod) |

**Verify:** the API pods turn Ready by themselves within about 10 s of the
database answering (readiness runs every 5 s; no restart is needed, the
connection pool reconnects). `curl -s localhost:8000/health` returns
`"database":"ok"`, then run `scripts/smoke-test.sh http://localhost:8000`.

## Roll back a release

When the problem started with a deploy, going back is faster and safer than
fixing forward. Every deploy is recorded with the commit it came from.

```bash
kubectl -n $NS rollout history deployment/tasks-api              # revisions and their change-cause (commit SHA + subject)
kubectl -n $NS rollout undo deployment/tasks-api                 # previous revision
kubectl -n $NS rollout undo deployment/tasks-api --to-revision=<n>
kubectl -n $NS rollout status deployment/tasks-api --timeout=180s
kubectl -n $NS get deploy tasks-api -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
curl -s localhost:8000/health                                    # "version" is the commit now running
```

The rolling update keeps `maxUnavailable: 0`: while a new pod cannot become
Ready, the old ones keep serving and the rollout simply hangs, so a bad release
usually costs nothing but a failed deploy job. The risky releases are the ones
that pass the readiness probe and still fail on real requests.

Afterwards: revert the offending commit on `develop` through a pull request.
Until then the next `scripts/k8s-deploy.sh` redeploys the bad version.

## After the incident

1. Keep the evidence: the alert's `activeAt`, the Loki queries and their results,
   the commands run and their time (UTC).
2. Write the timeline and a blameless post-mortem within a few days, with
   actions that have an owner and a date: see
   [postmortem.md](postmortem.md) for the format.
3. If an alert fired late, did not fire, or woke someone for nothing, fix the
   rule in `monitoring/alerts/` and add a test in `monitoring/alerts/tests/`.
