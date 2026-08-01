#!/usr/bin/env bash
# Restore kind kube-apiserver static Pod; stop local-debug systemd+dlv unit.
# See local-debug/apiserver/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
NODE="k8s-debug-control-plane"
MANIFEST="/etc/kubernetes/manifests/kube-apiserver.yaml"
MANIFEST_BAK="/etc/kubernetes/kube-apiserver.yaml.bak"
UNIT="kube-apiserver-debug.service"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --node NAME   kind control-plane node (default: k8s-debug-control-plane)
  -h, --help    show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node) NODE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if ! docker inspect "${NODE}" >/dev/null 2>&1; then
  echo "kind node '${NODE}' not found" >&2
  exit 1
fi

echo "==> stopping ${UNIT}..."
docker exec "${NODE}" systemctl stop "${UNIT}" 2>/dev/null || true
docker exec "${NODE}" systemctl disable "${UNIT}" 2>/dev/null || true
docker exec "${NODE}" rm -f "/etc/systemd/system/${UNIT}"
docker exec "${NODE}" rm -f /usr/local/bin/kube-apiserver-debug-run.sh
docker exec "${NODE}" systemctl daemon-reload

if docker exec "${NODE}" test -f "${MANIFEST_BAK}"; then
  echo "==> restoring static Pod manifest..."
  docker exec "${NODE}" mv "${MANIFEST_BAK}" "${MANIFEST}"
else
  echo "WARNING: ${MANIFEST_BAK} missing; cannot restore static Pod automatically" >&2
  echo "  Recreate cluster if API stays down:" >&2
  echo "    kind delete cluster --name k8s-debug" >&2
  echo "    kind create cluster --config ${LOCAL_DEBUG}/k8s-debug-kind.yaml --wait 5m" >&2
fi

echo "==> waiting for API / static pod..."
export KUBECONFIG="${LOCAL_DEBUG}/k8s-debug.kubeconfig"
ok=0
for _ in $(seq 1 60); do
  if kubectl --context kind-k8s-debug get --raw=/readyz >/dev/null 2>&1; then
    ok=1
    break
  fi
  sleep 1
done

n="$(kubectl --context kind-k8s-debug -n kube-system get pods -l component=kube-apiserver --no-headers 2>/dev/null | wc -l | tr -d ' ')"
echo "==> apiserver pods: ${n}"
if [[ "${ok}" == "1" ]]; then
  echo "==> API /readyz: ok"
else
  echo "==> API /readyz: still not ready; check:"
  echo "    kubectl --context kind-k8s-debug -n kube-system get pods -l component=kube-apiserver"
  echo "    docker exec ${NODE} ls /etc/kubernetes/manifests"
fi
echo "Done. Disconnect IDE Attach if still connected."
