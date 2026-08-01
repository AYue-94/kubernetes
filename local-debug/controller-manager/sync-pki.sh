#!/usr/bin/env bash
# Sync kind control-plane PKI into local-debug/controller-manager/pki for local CM debug.
# See local-debug/controller-manager/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKI_DIR="${SCRIPT_DIR}/pki"
CONTROL_PLANE="${1:-k8s-debug-control-plane}"

if ! docker inspect "${CONTROL_PLANE}" >/dev/null 2>&1; then
  echo "kind node '${CONTROL_PLANE}' not found" >&2
  exit 1
fi

mkdir -p "${PKI_DIR}"
echo "==> syncing pki from ${CONTROL_PLANE} -> ${PKI_DIR}"
docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/ca.crt" "${PKI_DIR}/ca.crt"
docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/ca.key" "${PKI_DIR}/ca.key"
docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/sa.key" "${PKI_DIR}/sa.key"
docker cp "${CONTROL_PLANE}:/etc/kubernetes/pki/front-proxy-ca.crt" "${PKI_DIR}/front-proxy-ca.crt"
ls -la "${PKI_DIR}"
echo "Done. You can F5 Debug kube-controller-manager now."
