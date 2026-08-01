#!/usr/bin/env bash
# Restore DaemonSet kube-proxy on a kind node; stop local-debug systemd+dlv unit.
# See local-debug/kube-proxy/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
NODE="k8s-debug-worker"
NODE_NAME="k8s-debug-worker"
CONTEXT="kind-k8s-debug"
UNIT="kube-proxy-debug.service"
DISABLE_LABEL="local-debug.kubernetes.io/kube-proxy"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --node NAME   kind node / Node name (default: k8s-debug-worker)
  -h, --help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node) NODE="$2"; NODE_NAME="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ ! -f "${LOCAL_DEBUG}/k8s-debug.kubeconfig" ]]; then
  kind get kubeconfig --name k8s-debug > "${LOCAL_DEBUG}/k8s-debug.kubeconfig"
fi
export KUBECONFIG="${LOCAL_DEBUG}/k8s-debug.kubeconfig"

if docker inspect "${NODE}" >/dev/null 2>&1; then
  echo "==> stopping ${UNIT} on ${NODE}..."
  docker exec "${NODE}" systemctl stop "${UNIT}" 2>/dev/null || true
  docker exec "${NODE}" systemctl disable "${UNIT}" 2>/dev/null || true
  docker exec "${NODE}" rm -f "/etc/systemd/system/${UNIT}" \
    /usr/local/bin/kube-proxy-debug-run.sh
  docker exec "${NODE}" systemctl daemon-reload || true
fi

echo "==> restoring DaemonSet scheduling on ${NODE_NAME}..."
kubectl --context "${CONTEXT}" label node "${NODE_NAME}" "${DISABLE_LABEL}-" 2>/dev/null || true
# Remove affinity we added (ignore if absent).
kubectl --context "${CONTEXT}" -n kube-system patch ds kube-proxy --type=json \
  -p='[{"op":"remove","path":"/spec/template/spec/affinity"}]' 2>/dev/null || true

echo "==> waiting for DaemonSet pod on ${NODE_NAME}..."
ok=0
for _ in $(seq 1 60); do
  n="$(kubectl --context "${CONTEXT}" -n kube-system get pods -l k8s-app=kube-proxy \
    --field-selector "spec.nodeName=${NODE_NAME}" --no-headers 2>/dev/null | wc -l | tr -d ' ' || echo 0)"
  if [[ "${n}" != "0" ]]; then
    ok=1
    break
  fi
  sleep 1
done

kubectl --context "${CONTEXT}" -n kube-system get pods -l k8s-app=kube-proxy -o wide
if [[ "${ok}" == "1" ]]; then
  echo "Done. DaemonSet kube-proxy is back on ${NODE_NAME}."
else
  echo "WARNING: no kube-proxy pod on ${NODE_NAME} yet; check DS events." >&2
fi
