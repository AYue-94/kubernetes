#!/usr/bin/env bash
# Build a debug kubelet, copy it (+ dlv) into a kind node, and restart kubelet under delve.
# See local-debug/kubelet/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NODE="k8s-debug-worker"
ARCH="$(uname -m)"
DLV_CONTINUE=1
DLV_PORT=56268
SKIP_BUILD=0
FORCE_DLV=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --node NAME       kind node container name (default: k8s-debug-worker)
  --arch ARCH       target GOARCH: arm64|amd64 (default: host arch)
  --port PORT       dlv listen port inside node (default: 56268)
  --no-continue     omit dlv --continue (kubelet waits for IDE attach)
  --skip-build      only sync existing binary + restart under dlv
  --force-dlv       always reinstall latest linux dlv (Cursor DAP needs >=1.7.3)
  -h, --help        show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node) NODE="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --port) DLV_PORT="$2"; shift 2 ;;
    --no-continue) DLV_CONTINUE=0; shift ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --force-dlv) FORCE_DLV=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 1 ;;
  esac
done

case "${ARCH}" in
  arm64|aarch64) ARCH=arm64 ;;
  x86_64|amd64) ARCH=amd64 ;;
  *) echo "unsupported arch: ${ARCH}" >&2; exit 1 ;;
esac

if ! docker inspect "${NODE}" >/dev/null 2>&1; then
  echo "kind node container '${NODE}' not found; create cluster first:" >&2
  echo "  kind create cluster --config ${LOCAL_DEBUG}/k8s-debug-kind.yaml --wait 5m" >&2
  exit 1
fi

KUBELET_BIN="${REPO_ROOT}/_output/local/bin/linux/${ARCH}/kubelet"
GOPATH_DIR="$(go env GOPATH)"
# Cross-compiled dlv ONLY — never use host-native $GOPATH/bin/dlv (darwin on macOS).
DLV_HOST_BIN="${GOPATH_DIR}/bin/linux_${ARCH}/dlv"

if [[ "${SKIP_BUILD}" != "1" ]]; then
  # go build avoids macOS system bash 3.2 vs make/hack needing >=4.2.
  echo "==> building kubelet (linux/${ARCH}, -N -l)..."
  mkdir -p "$(dirname "${KUBELET_BIN}")"
  cd "${REPO_ROOT}"
  GOOS=linux GOARCH="${ARCH}" CGO_ENABLED=0 \
    go build -gcflags="all=-N -l" -o "${KUBELET_BIN}" ./cmd/kubelet
else
  echo "==> skip build; using existing ${KUBELET_BIN}"
fi

if [[ ! -x "${KUBELET_BIN}" ]]; then
  echo "missing executable: ${KUBELET_BIN}" >&2
  exit 1
fi

need_dlv=0
if [[ "${FORCE_DLV}" == "1" ]]; then
  need_dlv=1
elif [[ ! -x "${DLV_HOST_BIN}" ]]; then
  need_dlv=1
elif ! file "${DLV_HOST_BIN}" | grep -q 'ELF'; then
  echo "==> ${DLV_HOST_BIN} is not a linux ELF binary; rebuilding..."
  need_dlv=1
fi

if [[ "${need_dlv}" == "1" ]]; then
  echo "==> building dlv for linux/${ARCH} (Cursor DAP needs delve >= 1.7.3)..."
  GOOS=linux GOARCH="${ARCH}" CGO_ENABLED=0 \
    go install github.com/go-delve/delve/cmd/dlv@latest
  DLV_HOST_BIN="${GOPATH_DIR}/bin/linux_${ARCH}/dlv"
fi

if [[ ! -x "${DLV_HOST_BIN}" ]]; then
  echo "failed to find linux dlv at ${DLV_HOST_BIN}" >&2
  exit 1
fi
if ! file "${DLV_HOST_BIN}" | grep -q 'ELF'; then
  echo "refusing to copy non-linux dlv into kind node: ${DLV_HOST_BIN}" >&2
  echo "  file: $(file "${DLV_HOST_BIN}")" >&2
  exit 1
fi
echo "==> host dlv: ${DLV_HOST_BIN} ($(file -b "${DLV_HOST_BIN}"))"

CONT_ARG=""
if [[ "${DLV_CONTINUE}" == "1" ]]; then
  CONT_ARG="--continue "
  echo "==> dlv will use --continue (node should stay Ready before attach)"
else
  echo "==> dlv WITHOUT --continue (attach before kubelet runs; node may go NotReady)"
fi

echo "==> installing dlv + kubelet into ${NODE}..."
docker exec "${NODE}" systemctl stop kubelet || true

# Backup stock kubelet once so restore-kubelet-debug.sh can put it back.
if ! docker exec "${NODE}" test -x /usr/bin/kubelet.kind-orig; then
  echo "==> backing up original kubelet -> /usr/bin/kubelet.kind-orig"
  docker exec "${NODE}" cp -f /usr/bin/kubelet /usr/bin/kubelet.kind-orig
  docker exec "${NODE}" chmod +x /usr/bin/kubelet.kind-orig
fi

docker cp "${DLV_HOST_BIN}" "${NODE}:/usr/local/bin/dlv"
docker exec "${NODE}" chmod +x /usr/local/bin/dlv
docker cp "${KUBELET_BIN}" "${NODE}:/usr/bin/kubelet"
docker exec "${NODE}" chmod +x /usr/bin/kubelet

# Keep kubeadm Environment vars; only wrap ExecStart with dlv.
# Flag order matters (dlv 1.2x+): `dlv exec [flags] <binary> -- <args>`.
# Putting `--continue` before `exec` makes dlv treat the binary path as a subcommand
# ("unknown command /usr/bin/kubelet") and crash-loop kubelet.
docker exec -i "${NODE}" bash -c "mkdir -p /etc/systemd/system/kubelet.service.d && cat > /etc/systemd/system/kubelet.service.d/99-delve.conf" <<EOF
[Service]
ExecStart=
ExecStart=/usr/local/bin/dlv exec --listen=0.0.0.0:${DLV_PORT} --headless=true --api-version=2 --accept-multiclient ${CONT_ARG}/usr/bin/kubelet -- \$KUBELET_KUBECONFIG_ARGS \$KUBELET_CONFIG_ARGS \$KUBELET_KUBEADM_ARGS \$KUBELET_EXTRA_ARGS
EOF

docker exec "${NODE}" systemctl daemon-reload
docker exec "${NODE}" systemctl start kubelet

echo "==> node dlv: $(docker exec "${NODE}" /usr/local/bin/dlv version | head -n 2 | tr '\n' ' ')"
echo "==> kubelet under dlv on ${NODE}:${DLV_PORT}"
echo "    Attach from IDE: 127.0.0.1:${DLV_PORT} (config: Attach kubelet)"
echo "    Logs: docker exec -it ${NODE} journalctl -u kubelet -f"
echo "    Restore later: ${SCRIPT_DIR}/restore-kubelet-debug.sh --node ${NODE}"
if docker exec "${NODE}" /usr/bin/kubelet --version >/dev/null 2>&1; then
  echo "    kubelet: $(docker exec "${NODE}" /usr/bin/kubelet --version)"
else
  echo "    kubelet: (waiting for attach — expected with --no-continue)"
fi
