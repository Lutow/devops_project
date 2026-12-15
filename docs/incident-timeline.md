# Incident timeline: `/tasks` fails with 500 while every probe is green

| | |
|---|---|
| Date | 2026-12-15 (all times UTC) |
| Environment | `tasks-local` (kind cluster created by Terraform), API `e4cc451`, 2 replicas, PostgreSQL 17 |
| Severity | SEV-2: every data endpoint fails, no data lost, no probe fails |
| Impact window | 16:35:58 to 16:39:54: **3 min 56 s** |
| Detected by | `TasksAPIErrorBudgetFastBurn` (critical) |
| Time to detect / to restore | **3 min 13 s** / **3 min 56 s** (from the first failed request) |
| Post-mortem | [postmortem.md](postmortem.md) |

**This incident was provoked on purpose** (a game day) to exercise the
monitoring of [observability.md](observability.md) and the
[runbook](runbook.md) on a real fault instead of a made-up story. The fault is
real (a real schema change in the running database, real failing requests, real
alerts), the traffic is synthetic
([`scripts/generate-traffic.sh`](../scripts/generate-traffic.sh), 2 workers).
Prometheus had been emptied and 8 minutes of healthy traffic generated first, so
that earlier test runs would not distort the alert windows.

Sources: **Loki** (application and PostgreSQL logs), **Prometheus** (`/api/v1/alerts`,
`activeAt`), **shell** (the `date -u` printed by each command). Nothing below is
reconstructed from memory.

## Timeline

| Time (UTC) | T+ (from the change) | Event | Source |
|---|---|---|---|
| 16:28:09 | | Healthy traffic starts (2 workers). | shell |
| 16:35:50 | | **Baseline**: only the `Watchdog` heartbeat alert fires, `tasks_api:http_error_ratio:rate5m` = 0. | Prometheus |
| 16:35:57 | 0:00 | **Cause.** In `postgres-0`: `ALTER TABLE tasks RENAME COLUMN title TO name`. The running API (`e4cc451`) still reads and writes `tasks.title`. | shell |
| 16:35:58 | 0:01 | **Impact starts.** First failed request: `sqlalchemy.exc.ProgrammingError: (psycopg.errors.UndefinedColumn) column tasks.title does not exist`, request id `79fc3691ef1e41ef863ff3beeb177d38`, answered 500. | Loki |
| 16:35:58 | 0:01 | `GET /health` answers `200 {"status":"ok","database":"ok"}` and keeps doing so: **zero** `health check failed` lines for the whole incident. Both pods stay Ready, nothing restarts. | shell, Loki |
| 16:36:41 | 0:44 | `TasksAPIErrorBudgetSlowBurn` condition becomes true: `pending` (it needs 15 min). | Prometheus (`activeAt`) |
| 16:37:11 | 1:14 | `TasksAPIErrorBudgetFastBurn` condition becomes true (5 min **and** 1 h ratios above 7.2 %): `pending`. The 1 h window, full of healthy requests, took 74 s to cross the threshold. | Prometheus (`activeAt`) |
| 16:39:11 | 3:14 | **Detection.** `TasksAPIErrorBudgetFastBurn` goes `firing` (`pending` + its 2 min `for`). Seen on the alerts page at 16:39:22. | Prometheus |
| 16:39:29 | 3:32 | Responder starts the runbook, section *High error rate (5xx)*. `kubectl get pods`: 2/2 Ready, 0 restarts. `rollout history`: still revision 1, **no deploy** in the last hour. `/health`: ok. Conclusion: not the platform, not a release. | shell |
| 16:39:29 | 3:32 | Prometheus: 5xx rate about 5.7 req/s on each of `GET /tasks`, `POST /tasks`, `GET /tasks/{task_id}`; 5 min error ratio 0.75. Every route that touches the table fails. | Prometheus |
| 16:39:40 | 3:43 | Loki `{app="tasks-api", level="ERROR"}` returns the SQL error `column tasks.title does not exist`, first seen at 16:35:58. | Loki |
| 16:39:46 | 3:49 | `psql \d tasks`: the column is called `name`. The PostgreSQL log shows the same `ERROR: column tasks.title does not exist`. **Root cause identified.** | shell, Loki |
| 16:39:53 | 3:56 | **Mitigation.** `ALTER TABLE tasks RENAME COLUMN name TO title` (the inverse statement, as the runbook says). No restart, no rollout. | shell |
| 16:39:54 | 3:57 | **Impact ends.** `GET /tasks` 200 (existing rows intact), `POST /tasks` 201, `scripts/smoke-test.sh` passes. | shell |
| 16:40:00 | 4:03 | `FastBurn` still `firing`: its 5 min window still contains the failures (ratio 0.84). | Prometheus |
| 16:44:45 | 8:48 | `tasks_api:http_error_ratio:rate5m` = 0.07 (< 7.2 %): **`FastBurn` resolved.** | Prometheus |
| 16:51:41 | 15:44 | `TasksAPIErrorBudgetSlowBurn` goes `firing` (`pending` since 16:36:41, plus 15 min), twelve minutes after the fix: its 30 min and 6 h windows still hold the failures. A warning (ticket), not a page. Seen at 16:51:50. | Prometheus |
| 17:09:47 | 1:33:50 | `tasks_api:http_error_ratio:rate30m` falls to 0.028 (< 3 %) as the failures leave the 30 min window: **`SlowBurn` resolved. No alert left: all clear.** | Prometheus |

## What the numbers say

- Requests during the impact window (probes and `/metrics` excluded): **5,854
  failed out of 5,875** (99.6 %), the three data routes alike (1,951 each for
  `GET /tasks`, `POST /tasks`, `GET /tasks/{task_id}`; `PATCH` and `DELETE` are
  rare because the traffic generator only updates a task it managed to create).
  The 21 that did not fail were served in the first second of the window (before
  the rename) and in the last one (after the revert, including the verification
  requests). Nothing failed in the 20 minutes before (no 5xx at all) and nothing in
  the 10 minutes after (0 of 13,909).
- At 99.6 % errors the burn rate is about **199 times** the budget rate (0.996 /
  0.005). A full outage of 3 min 56 s uses 1.8 % of the 30-day error budget
  (0.5 % of 30 days is 216 min of total outage; 3.93 / 216), which is what the
  14.4x fast-burn threshold is designed to catch (2 % of the budget per hour).
- Probes: `/health` never failed, so the Kubernetes readiness probe and the
  `TasksAPIUnavailable` / `TasksDatabaseUnreachable` alerts, which read what the
  probes read, stayed silent. Only the symptom-based alert saw the problem.
- No data was lost: the rename kept the column's content, and every write was
  rejected while it lasted.

## Queries used

```logql
{app="tasks-api", level="ERROR"}                                     # first error and its SQL
sum(count_over_time({app="tasks-api"} |= "request completed" | json | route!~"/health.*|/metrics" | status_code >= 500 [237s]))   # 5854
sum(count_over_time({app="tasks-api"} |= "health check failed" [10m]))                                                          # none
```

```promql
sum by (method, path, status) (rate(http_requests_total{status=~"5..", path!~"/health.*|/metrics"}[5m]))
tasks_api:http_error_ratio:rate5m
ALERTS{alertname=~"TasksAPIErrorBudget.*"}
```
