#!/usr/bin/env bash
# Static checks of monitoring/, run by CI (job "monitoring") and by hand.
# Needs no cluster:
#   1. alert rules: promtool syntax check + unit tests (monitoring/alerts/tests)
#   2. Grafana dashboards: valid JSON
#   3. Kustomize: monitoring/ renders
#   4. Helm: the three charts render with our values (skipped without helm)
#
#   scripts/check-monitoring.sh
set -euo pipefail

# Same Prometheus version as the chart (kube-prometheus-stack 96.2.2), pinned
# by digest. Without a local promtool, Docker is the only requirement. Keep in
# sync with PROMETHEUS_VERSION in .github/workflows/ci.yml.
PROMTOOL_IMAGE="prom/prometheus:v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "CHECK FAIL: $*" >&2
  exit 1
}

# ------------------------------------------------------------------ 1. alerts
echo "==> Alert rules (promtool)"
rules_manifest="monitoring/alerts/tasks-api-rules.yaml"
[[ -f "$rules_manifest" ]] || fail "$rules_manifest is missing"

# promtool reads plain rule files, the cluster wants a PrometheusRule resource.
# The manifest keeps `spec:` as its last key, so the groups are everything below
# it, de-indented by two spaces. One source of truth for both.
sed -n '/^spec:/,$p' "$rules_manifest" | tail -n +2 | sed 's/^  //' > "$work/rules.yml"
head -n 1 "$work/rules.yml" | grep -q '^groups:' \
  || fail "$rules_manifest: 'spec:' must be the last key and start with 'groups:'"
cp monitoring/alerts/tests/*.test.yaml "$work/"

# A promtool on the PATH is used as is (CI installs the pinned release);
# otherwise run it from the pinned image.
if command -v promtool > /dev/null 2>&1; then
  promtool() { (cd "$work" && command promtool "$@"); }
else
  # Docker Desktop cannot see Git Bash's /tmp: give it the Windows path there
  # (cygpath exists only in Git Bash / MSYS). MSYS_NO_PATHCONV keeps /work intact.
  mount_dir="$(cygpath -m "$work" 2> /dev/null || echo "$work")"
  promtool() {
    MSYS_NO_PATHCONV=1 docker run --rm --entrypoint promtool \
      -v "$mount_dir:/work" -w /work "$PROMTOOL_IMAGE" "$@"
  }
fi
promtool check rules rules.yml
for t in "$work"/*.test.yaml; do
  promtool test rules "$(basename "$t")"
done

# --------------------------------------------------------------- 2. dashboards
echo "==> Grafana dashboards (JSON)"
shopt -s nullglob
dashboards=(monitoring/dashboards/*.json)
shopt -u nullglob
for d in "${dashboards[@]}"; do
  if command -v jq > /dev/null 2>&1; then
    jq -e '.panels | length > 0' "$d" > /dev/null || fail "$d: invalid JSON or no panels"
  elif command -v python > /dev/null 2>&1; then
    python -c 'import json,sys; assert json.load(open(sys.argv[1]))["panels"]' "$d" \
      || fail "$d: invalid JSON or no panels"
  else
    echo "    (no jq or python: $d not checked)"
  fi
  echo "    $d ok"
done

# ----------------------------------------------------------------- 3. kustomize
if [[ -f monitoring/kustomization.yaml ]]; then
  echo "==> Kustomize (monitoring/)"
  kubectl kustomize monitoring > "$work/rendered.yaml" || fail "kubectl kustomize monitoring failed"
  echo "    $(grep -c '^kind:' "$work/rendered.yaml") resources rendered"
fi

# ---------------------------------------------------------------------- 4. helm
if command -v helm > /dev/null 2>&1 && [[ -f scripts/monitoring-deploy.sh ]]; then
  echo "==> Helm charts render with monitoring/values/"
  bash scripts/monitoring-deploy.sh --template-only > /dev/null
  echo "    kube-prometheus-stack, loki, alloy ok"
else
  echo "==> Helm: skipped (helm or scripts/monitoring-deploy.sh not available)"
fi

echo "Monitoring checks passed."
