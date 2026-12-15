#!/usr/bin/env bash
# Post-deployment smoke tests, run by CI after each deploy and by hand.
#
#   scripts/smoke-test.sh <base-url> [expected-version]
#
# expected-version: commit SHA the deployed image must report in /health.
set -euo pipefail

[[ $# -ge 1 && $# -le 2 ]] || {
  echo "usage: $0 <base-url> [expected-version]" >&2
  exit 1
}
base_url="${1%/}"
expected_version="${2:-}"

fail() {
  echo "SMOKE FAIL: $*" >&2
  exit 1
}

echo "==> GET /health"
health="$(curl -fsS "$base_url/health")" || fail "/health did not return 2xx"
echo "$health"
grep -q '"status":"ok"' <<<"$health" || fail "/health status is not ok"
if [[ -n "$expected_version" ]]; then
  grep -q "\"version\":\"$expected_version\"" <<<"$health" \
    || fail "/health does not report version $expected_version"
fi

echo "==> POST /tasks then GET /tasks/{id}"
created="$(curl -fsS -X POST "$base_url/tasks" \
  -H 'content-type: application/json' -d '{"title":"smoke test"}')" \
  || fail "POST /tasks failed"
id="$(sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p' <<<"$created")"
[[ -n "$id" ]] || fail "no id in POST /tasks response: $created"
curl -fsS "$base_url/tasks/$id" >/dev/null || fail "GET /tasks/$id failed"

echo "==> GET /metrics"
# Not an exact value: with several replicas each pod has its own counter.
# Captured first: `curl | grep -q` under pipefail can fail on SIGPIPE.
metrics="$(curl -fsS "$base_url/metrics")" || fail "GET /metrics failed"
grep -q '^app_tasks_created_total' <<<"$metrics" \
  || fail "/metrics does not expose app_tasks_created_total"

echo "Smoke tests passed against $base_url"
