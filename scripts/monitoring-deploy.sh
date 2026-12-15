#!/usr/bin/env bash
# Deploy the observability stack to the current kubectl context:
#   Prometheus + Alertmanager + Grafana (kube-prometheus-stack), Loki, Alloy,
#   then our ServiceMonitor, alert rules and dashboards (monitoring/).
#
#   scripts/monitoring-deploy.sh                 install or upgrade
#   scripts/monitoring-deploy.sh --template-only render the charts, install nothing
#                                                (CI: no cluster needed)
#
# Idempotent: run it again after editing monitoring/.
set -euo pipefail

# Pinned chart versions: the same command gives the same stack.
KPS_CHART_VERSION="96.2.2"   # Prometheus v3.17, Grafana 12, Alertmanager
LOKI_CHART_VERSION="7.7.0"   # Loki 3.6
ALLOY_CHART_VERSION="1.17.0" # Grafana Alloy 1.23
NAMESPACE="monitoring"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
values="$repo_root/monitoring/values"

template_only=false
case "${1:-}" in
  "") ;;
  --template-only) template_only=true ;;
  *)
    echo "usage: $0 [--template-only]" >&2
    exit 1
    ;;
esac

command -v helm > /dev/null || {
  echo "error: helm is required (winget install Helm.Helm, brew install helm)" >&2
  exit 1
}

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update > /dev/null
helm repo add grafana https://grafana.github.io/helm-charts --force-update > /dev/null
helm repo update prometheus-community grafana > /dev/null

if $template_only; then
  helm template monitoring prometheus-community/kube-prometheus-stack --version "$KPS_CHART_VERSION" \
    --namespace "$NAMESPACE" -f "$values/kube-prometheus-stack.yaml"
  helm template loki grafana/loki --version "$LOKI_CHART_VERSION" \
    --namespace "$NAMESPACE" -f "$values/loki.yaml"
  helm template alloy grafana/alloy --version "$ALLOY_CHART_VERSION" \
    --namespace "$NAMESPACE" -f "$values/alloy.yaml"
  exit 0
fi

echo "==> Namespace $NAMESPACE"
# Terraform (infra/) creates it with the right Pod Security level (node-exporter
# needs host access: "privileged"). Only create a bare one on a cluster made
# without Terraform, and give it that level.
if ! kubectl get namespace "$NAMESPACE" > /dev/null 2>&1; then
  kubectl create namespace "$NAMESPACE"
  kubectl label namespace "$NAMESPACE" pod-security.kubernetes.io/enforce=privileged
fi

echo "==> Grafana admin credentials"
# Random password, created once and kept in the cluster: never in Git, never
# overwritten on upgrades.
if ! kubectl -n "$NAMESPACE" get secret grafana-admin > /dev/null 2>&1; then
  kubectl -n "$NAMESPACE" create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -hex 16)"
fi

echo "==> kube-prometheus-stack $KPS_CHART_VERSION (Prometheus, Alertmanager, Grafana)"
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --version "$KPS_CHART_VERSION" --namespace "$NAMESPACE" \
  -f "$values/kube-prometheus-stack.yaml" --wait --timeout 10m

echo "==> Loki $LOKI_CHART_VERSION"
helm upgrade --install loki grafana/loki \
  --version "$LOKI_CHART_VERSION" --namespace "$NAMESPACE" \
  -f "$values/loki.yaml" --wait --timeout 10m

echo "==> Alloy $ALLOY_CHART_VERSION (log collection)"
helm upgrade --install alloy grafana/alloy \
  --version "$ALLOY_CHART_VERSION" --namespace "$NAMESPACE" \
  -f "$values/alloy.yaml" --wait --timeout 5m

echo "==> ServiceMonitor, alert rules, dashboards"
kubectl apply -k "$repo_root/monitoring"

cat << EOF

Monitoring is up. Open the UIs with a port-forward:

  kubectl -n $NAMESPACE port-forward svc/monitoring-grafana 3000:80
      Grafana       http://localhost:3000   user: admin
      password:     kubectl -n $NAMESPACE get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
  kubectl -n $NAMESPACE port-forward svc/monitoring-kube-prometheus-prometheus 9090
      Prometheus    http://localhost:9090/alerts
  kubectl -n $NAMESPACE port-forward svc/monitoring-kube-prometheus-alertmanager 9093
      Alertmanager  http://localhost:9093
EOF
