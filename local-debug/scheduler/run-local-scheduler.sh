#!/usr/bin/env bash
# Run local kube-scheduler against kind cluster "k8s-debug".
# Prerequisite: in-cluster scheduler disabled (manifest moved aside).
# See local-debug/scheduler/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
KUBECONFIG_FILE="${LOCAL_DEBUG}/k8s-debug.kubeconfig"
CONTEXT="kind-k8s-debug"

if [[ ! -f "${KUBECONFIG_FILE}" ]]; then
  echo "missing ${KUBECONFIG_FILE}, exporting from kind..."
  kind get kubeconfig --name k8s-debug > "${KUBECONFIG_FILE}"
fi

# Ensure in-cluster scheduler is not running.
count="$(kubectl --context "${CONTEXT}" -n kube-system get pods -l component=kube-scheduler --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [[ "${count}" != "0" ]]; then
  echo "in-cluster kube-scheduler still running; move manifest aside first:"
  echo "  docker exec k8s-debug-control-plane mv /etc/kubernetes/manifests/kube-scheduler.yaml /etc/kubernetes/kube-scheduler.yaml.bak"
  exit 1
fi

export KUBECONFIG="${KUBECONFIG_FILE}"
cd "${REPO_ROOT}"
exec go run ./cmd/kube-scheduler \
  --kubeconfig="${KUBECONFIG_FILE}" \
  --authentication-kubeconfig="${KUBECONFIG_FILE}" \
  --authorization-kubeconfig="${KUBECONFIG_FILE}" \
  --leader-elect=false \
  -v=4 \
  "$@"
