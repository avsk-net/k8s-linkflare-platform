#!/usr/bin/env bash
# Build the whole platform on a fresh kind cluster. Safe to re-run: every step is idempotent.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
mkdir -p "${ROOT}/.lab"

if ! kind get clusters 2>/dev/null | grep -qx "${CLUSTER}"; then
  log "creating kind cluster '${CLUSTER}' (3 nodes)"
  kind create cluster --name "${CLUSTER}" --image "${KIND_NODE_IMAGE}" --config "${ROOT}/kind/kind-config.yaml" \
    --kubeconfig "${KUBECONFIG}" --wait 0s
else
  kind export kubeconfig --name "${CLUSTER}" --kubeconfig "${KUBECONFIG}"
fi

helm repo add cilium https://helm.cilium.io >/dev/null
helm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo update >/dev/null

log "Cilium ${CILIUM_VERSION} (CNI + NetworkPolicy enforcement)"
helm upgrade --install cilium cilium/cilium --version "${CILIUM_VERSION#v}" -n kube-system \
  -f "${ROOT}/platform/values/cilium.yaml" --wait --timeout 15m
kubectl wait --for=condition=Ready node --all --timeout=180s

log "cert-manager ${CERT_MANAGER_VERSION}"
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version "${CERT_MANAGER_VERSION}" \
  -n cert-manager --create-namespace --set crds.enabled=true --wait --timeout 5m

log "Envoy Gateway ${ENVOY_GATEWAY_VERSION} (its chart installs the Gateway API CRDs)"
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm --version "${ENVOY_GATEWAY_VERSION}" \
  -n envoy-gateway-system --create-namespace --wait --timeout 5m

log "CloudNativePG operator ${CNPG_VERSION}"
helm upgrade --install cnpg cnpg/cloudnative-pg --version "${CNPG_VERSION}" -n cnpg-system --create-namespace \
  --wait --timeout 5m

log "metrics-server (resource metrics for kubectl top and the CPU HPA)"
helm upgrade --install metrics-server metrics-server/metrics-server --version "${METRICS_SERVER_VERSION}" \
  -n kube-system --set 'args={--kubelet-insecure-tls}' --wait --timeout 3m

log "Prometheus + prometheus-adapter (custom-metric HPA; the full stack is project P7)"
helm upgrade --install prometheus prometheus-community/prometheus --version "${PROMETHEUS_VERSION}" \
  -n monitoring --create-namespace -f "${ROOT}/platform/values/prometheus.yaml" --wait --timeout 5m
helm upgrade --install prometheus-adapter prometheus-community/prometheus-adapter \
  --version "${PROMETHEUS_ADAPTER_VERSION}" -n monitoring -f "${ROOT}/platform/values/prometheus-adapter.yaml" \
  --wait --timeout 5m

log "platform resources (issuer, gateway) via Kustomize overlay '${OVERLAY:-dev}'"
kubectl apply -k "${ROOT}/platform/overlays/${OVERLAY:-dev}"
kubectl -n cert-manager wait --for=condition=Ready clusterissuer/linkflare-ca --timeout=120s

"${ROOT}/scripts/deploy.sh"
log "cluster is ready. Try: make smoke"
