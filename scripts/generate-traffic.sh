#!/usr/bin/env bash
# Generate realistic API traffic: dashboards and alerts need requests to show
# anything (demo, incident drills, checking the SLO queries).
#
#   scripts/generate-traffic.sh <base-url> [duration-seconds] [workers]
#
#   scripts/generate-traffic.sh http://localhost:8000          # 60 s, 4 workers
#   scripts/generate-traffic.sh http://localhost:8000 600 8    # 10 min, 8 workers
#
# Each worker loops over create / list / read / update / delete, plus one
# request for a task that does not exist (a 404: a client error, which must
# NOT count against the availability SLO). Prints the status code histogram.
set -euo pipefail

[[ $# -ge 1 && $# -le 3 ]] || {
  echo "usage: $0 <base-url> [duration-seconds] [workers]" >&2
  exit 1
}
base_url="${1%/}"
duration="${2:-60}"
workers="${3:-4}"
[[ "$duration" =~ ^[0-9]+$ && "$workers" =~ ^[0-9]+$ ]] || {
  echo "error: duration and workers must be integers" >&2
  exit 1
}

codes="$(mktemp)"
trap 'rm -f "$codes"' EXIT

# req <METHOD> <path> [json-body]: prints the response body, logs the status.
req() {
  local method="$1" path="$2" body="${3:-}" out
  local args=(-s -m 5 -X "$method" -w '\n%{http_code}' "$base_url$path")
  [[ -n "$body" ]] && args+=(-H 'content-type: application/json' -d "$body")
  out="$(curl "${args[@]}" || printf '\n000')"
  # One line per request; appends of one short line are atomic.
  echo "${out##*$'\n'}" >> "$codes"
  echo "${out%$'\n'*}"
}

worker() {
  local end=$((SECONDS + duration)) created id
  while ((SECONDS < end)); do
    created="$(req POST /tasks '{"title":"traffic"}')"
    id="$(sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p' <<< "$created")"
    req GET /tasks > /dev/null
    if [[ -n "$id" ]]; then
      req GET "/tasks/$id" > /dev/null
      req PATCH "/tasks/$id" '{"done":true}' > /dev/null
      req DELETE "/tasks/$id" > /dev/null
    fi
    req GET /tasks/0 > /dev/null
    sleep 0.2
  done
}

echo "==> $workers workers for ${duration}s against $base_url"
for _ in $(seq "$workers"); do
  worker &
done
wait

echo "==> Status codes"
sort "$codes" | uniq -c | sort -rn
