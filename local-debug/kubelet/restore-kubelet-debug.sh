#!/usr/bin/env bash
# Restore kind node kubelet to non-debug mode (remove dlv wrapper, restore original binary).
# See local-debug/kubelet/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
NODE="k8s-debug-worker"
BACKUP="/usr/bin/kubelet.kind-orig"
FALLBACK_NODE="k8s-debug-control-plane"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Restore kubelet on a kind node after debug:
  - remove /etc/systemd/system/kubelet.service.d/99-delve.conf
  - restore /usr/bin/kubelet from ${BACKUP} (created by sync-kubelet-debug.sh)
  - if backup missing, copy kubelet from ${FALLBACK_NODE} (if present and not under dlv)
  - systemctl daemon-reload && restart kubelet

Options:
  --node NAME           target kind node (default: k8s-debug-worker)
  --fallback-node NAME  source node when backup missing (default: k8s-debug-control-plane)
  -h, --help            show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node) NODE="$2"; shift 2 ;;
    --fallback-node) FALLBACK_NODE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if ! docker inspect "${NODE}" >/dev/null 2>&1; then
  echo "kind node container '${NODE}' not found; create cluster first:" >&2
  echo "  kind create cluster --config ${LOCAL_DEBUG}/k8s-debug-kind.yaml --wait 5m" >&2
  exit 1
fi

echo "==> stopping kubelet on ${NODE}..."
docker exec "${NODE}" systemctl stop kubelet || true

echo "==> removing dlv drop-in..."
docker exec "${NODE}" rm -f /etc/systemd/system/kubelet.service.d/99-delve.conf

restored=0
if docker exec "${NODE}" test -x "${BACKUP}"; then
  echo "==> restoring kubelet from ${BACKUP}..."
  docker exec "${NODE}" cp -f "${BACKUP}" /usr/bin/kubelet
  docker exec "${NODE}" chmod +x /usr/bin/kubelet
  restored=1
elif docker inspect "${FALLBACK_NODE}" >/dev/null 2>&1; then
  # Prefer control-plane binary only if that node is not itself under dlv debug.
  if docker exec "${FALLBACK_NODE}" test -f /etc/systemd/system/kubelet.service.d/99-delve.conf; then
    echo "fallback node ${FALLBACK_NODE} is also under dlv; skip copy" >&2
  elif docker exec "${FALLBACK_NODE}" test -x /usr/bin/kubelet; then
    echo "==> no backup on ${NODE}; copying kubelet from ${FALLBACK_NODE}..."
    docker cp "${FALLBACK_NODE}:/usr/bin/kubelet" /tmp/kubelet.kind-restore.$$
    docker cp /tmp/kubelet.kind-restore.$$ "${NODE}:/usr/bin/kubelet"
    rm -f /tmp/kubelet.kind-restore.$$
    docker exec "${NODE}" chmod +x /usr/bin/kubelet
    restored=1
  fi
fi

if [[ "${restored}" != "1" ]]; then
  echo "WARNING: could not restore original kubelet binary." >&2
  echo "  Kept current /usr/bin/kubelet (may still be your debug build)." >&2
  echo "  Only removed dlv wrapper. For a clean binary, recreate the cluster:" >&2
  echo "    kind delete cluster --name k8s-debug" >&2
  echo "    kind create cluster --config ${LOCAL_DEBUG}/k8s-debug-kind.yaml --wait 5m" >&2
fi

docker exec "${NODE}" systemctl daemon-reload
docker exec "${NODE}" systemctl start kubelet

echo "==> waiting for kubelet active..."
for _ in $(seq 1 20); do
  if docker exec "${NODE}" systemctl is-active kubelet >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

echo "==> status: $(docker exec "${NODE}" systemctl is-active kubelet 2>/dev/null || echo unknown)"
echo "    version: $(docker exec "${NODE}" /usr/bin/kubelet --version 2>/dev/null || echo n/a)"
echo "    drop-in gone: $(docker exec "${NODE}" bash -c '[[ ! -f /etc/systemd/system/kubelet.service.d/99-delve.conf ]] && echo yes || echo no')"
echo "    IDE: disconnect Attach kubelet if still connected"
echo "Done."
