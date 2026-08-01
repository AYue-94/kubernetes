#!/usr/bin/env bash
# Run local kube-controller-manager against kind cluster "k8s-debug".
# Prerequisite: in-cluster controller-manager disabled (manifest moved aside).
# See local-debug/controller-manager/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
KUBECONFIG_FILE="${LOCAL_DEBUG}/k8s-debug.kubeconfig"
PKI_DIR="${SCRIPT_DIR}/pki"
CONTEXT="kind-k8s-debug"
CONTROL_PLANE="k8s-debug-control-plane"

if [[ ! -f "${KUBECONFIG_FILE}" ]]; then
  echo "missing ${KUBECONFIG_FILE}, exporting from kind..."
  kind get kubeconfig --name k8s-debug > "${KUBECONFIG_FILE}"
fi

# Ensure in-cluster controller-manager is not running.
count="$(kubectl --context "${CONTEXT}" -n kube-system get pods -l component=kube-controller-manager --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [[ "${count}" != "0" ]]; then
  echo "in-cluster kube-controller-manager still running; move manifest aside first:"
  echo "  docker exec ${CONTROL_PLANE} mv /etc/kubernetes/manifests/kube-controller-manager.yaml /etc/kubernetes/kube-controller-manager.yaml.bak"
  exit 1
fi

# Pull signing / SA keys from kind so CSR & related controllers behave closer to in-cluster.
mkdir -p "${PKI_DIR}"
need_pki=0
for f in ca.crt ca.key sa.key front-proxy-ca.crt; do
  if [[ ! -f "${PKI_DIR}/${f}" ]]; then
    need_pki=1
    break
  fi
done
if [[ "${need_pki}" == "1" ]]; then
  if ! docker inspect "${CONTROL_PLANE}" >/dev/null 2>&1; then
    echo "control-plane ${CONTROL_PLANE} not found; cannot sync pki" >&2
    exit 1
  fi
  echo "==> syncing pki from ${CONTROL_PLANE} -> ${PKI_DIR}"
  docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/ca.crt" "${PKI_DIR}/ca.crt"
  docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/ca.key" "${PKI_DIR}/ca.key"
  docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/sa.key" "${PKI_DIR}/sa.key"
  docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/front-proxy-ca.crt" "${PKI_DIR}/front-proxy-ca.crt"
fi

export KUBECONFIG="${KUBECONFIG_FILE}"
cd "${REPO_ROOT}"
# --use-service-account-credentials=false: local process has no projected SA tokens.
# Extra flags (e.g. --controllers=deployment,replicaset) can be passed after the script.
exec go run ./cmd/kube-controller-manager \
  --kubeconfig="${KUBECONFIG_FILE}" \
  --authentication-kubeconfig="${KUBECONFIG_FILE}" \
  --authorization-kubeconfig="${KUBECONFIG_FILE}" \
  --leader-elect=false \
  --use-service-account-credentials=false \
  --controllers='*,bootstrapsigner,tokencleaner' \
  --cluster-name=k8s-debug \
  --allocate-node-cidrs=true \
  --cluster-cidr=10.244.0.0/16 \
  --service-cluster-ip-range=10.96.0.0/16 \
  --cluster-signing-cert-file="${PKI_DIR}/ca.crt" \
  --cluster-signing-key-file="${PKI_DIR}/ca.key" \
  --root-ca-file="${PKI_DIR}/ca.crt" \
  --client-ca-file="${PKI_DIR}/ca.crt" \
  --service-account-private-key-file="${PKI_DIR}/sa.key" \
  --requestheader-client-ca-file="${PKI_DIR}/front-proxy-ca.crt" \
  -v=4 \
  "$@"
