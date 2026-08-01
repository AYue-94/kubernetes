#!/usr/bin/env bash
# Build debug kube-proxy, exclude DaemonSet from a kind node, run under dlv via systemd.
# See local-debug/kube-proxy/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NODE="k8s-debug-worker"
NODE_NAME="k8s-debug-worker"
ARCH="$(uname -m)"
DLV_CONTINUE=1
DLV_PORT=56270
SKIP_BUILD=0
FORCE_DLV=0
CONTEXT="kind-k8s-debug"
UNIT="kube-proxy-debug.service"
PROXY_BIN_NODE="/usr/local/bin/kube-proxy-debug"
WRAPPER="/usr/local/bin/kube-proxy-debug-run.sh"
CONF_DIR="/var/lib/kube-proxy"
DISABLE_LABEL="local-debug.kubernetes.io/kube-proxy"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Stop DaemonSet kube-proxy on one kind node and run a debug binary under delve.

Options:
  --node NAME         kind node container / Node name (default: k8s-debug-worker)
  --arch ARCH         target GOARCH (default: host)
  --port PORT         dlv listen port (default: 56270)
  --no-continue       omit dlv --continue
  --skip-build        reuse existing binary
  --force-dlv         rebuild linux dlv
  -h, --help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node) NODE="$2"; NODE_NAME="$2"; shift 2 ;;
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
  echo "kind node '${NODE}' not found; create cluster first:" >&2
  echo "  kind create cluster --config ${LOCAL_DEBUG}/k8s-debug-kind.yaml --wait 5m" >&2
  exit 1
fi

if [[ ! -f "${LOCAL_DEBUG}/k8s-debug.kubeconfig" ]]; then
  kind get kubeconfig --name k8s-debug > "${LOCAL_DEBUG}/k8s-debug.kubeconfig"
fi
export KUBECONFIG="${LOCAL_DEBUG}/k8s-debug.kubeconfig"

PROXY_BIN="${REPO_ROOT}/_output/local/bin/linux/${ARCH}/kube-proxy"
GOPATH_DIR="$(go env GOPATH)"
DLV_HOST_BIN="${GOPATH_DIR}/bin/linux_${ARCH}/dlv"

if [[ "${SKIP_BUILD}" != "1" ]]; then
  echo "==> building kube-proxy (linux/${ARCH}, -N -l)..."
  mkdir -p "$(dirname "${PROXY_BIN}")"
  cd "${REPO_ROOT}"
  GOOS=linux GOARCH="${ARCH}" CGO_ENABLED=0 \
    go build -gcflags="all=-N -l" -o "${PROXY_BIN}" ./cmd/kube-proxy
else
  echo "==> skip build; using ${PROXY_BIN}"
fi
if [[ ! -x "${PROXY_BIN}" ]]; then
  echo "missing ${PROXY_BIN}" >&2
  exit 1
fi

need_dlv=0
if [[ "${FORCE_DLV}" == "1" ]]; then
  need_dlv=1
elif [[ ! -x "${DLV_HOST_BIN}" ]]; then
  need_dlv=1
elif ! file "${DLV_HOST_BIN}" | grep -q 'ELF'; then
  need_dlv=1
fi
if [[ "${need_dlv}" == "1" ]]; then
  echo "==> building dlv for linux/${ARCH}..."
  GOOS=linux GOARCH="${ARCH}" CGO_ENABLED=0 \
    go install github.com/go-delve/delve/cmd/dlv@latest
  DLV_HOST_BIN="${GOPATH_DIR}/bin/linux_${ARCH}/dlv"
fi
if [[ ! -x "${DLV_HOST_BIN}" ]] || ! file "${DLV_HOST_BIN}" | grep -q 'ELF'; then
  echo "need linux ELF dlv at ${DLV_HOST_BIN}" >&2
  exit 1
fi

CP_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' k8s-debug-control-plane)"
if [[ -z "${CP_IP}" ]]; then
  echo "failed to resolve control-plane IP" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

kubectl --context "${CONTEXT}" -n kube-system get cm kube-proxy \
  -o jsonpath='{.data.config\.conf}' > "${TMP}/config.conf"
# Raise logging verbosity for debug sessions.
if grep -q '^[[:space:]]*verbosity:' "${TMP}/config.conf"; then
  sed -i.bak -E 's/^([[:space:]]*verbosity:)[[:space:]]*[0-9]+/\1 4/' "${TMP}/config.conf"
  rm -f "${TMP}/config.conf.bak"
fi

# Host kubeconfig uses 127.0.0.1:<mapped>; rewrite for reachability from inside the node.
sed -E "s#server: https://127.0.0.1:[0-9]+#server: https://${CP_IP}:6443#" \
  "${LOCAL_DEBUG}/k8s-debug.kubeconfig" > "${TMP}/kubeconfig.conf"

echo "==> excluding DaemonSet kube-proxy from node ${NODE_NAME}..."
kubectl --context "${CONTEXT}" label node "${NODE_NAME}" "${DISABLE_LABEL}=debug" --overwrite >/dev/null
kubectl --context "${CONTEXT}" -n kube-system patch ds kube-proxy --type=strategic -p "{
  \"spec\": {
    \"template\": {
      \"spec\": {
        \"affinity\": {
          \"nodeAffinity\": {
            \"requiredDuringSchedulingIgnoredDuringExecution\": {
              \"nodeSelectorTerms\": [{
                \"matchExpressions\": [{
                  \"key\": \"${DISABLE_LABEL}\",
                  \"operator\": \"DoesNotExist\"
                }]
              }]
            }
          }
        }
      }
    }
  }
}" >/dev/null

for _ in $(seq 1 60); do
  n="$(kubectl --context "${CONTEXT}" -n kube-system get pods -l k8s-app=kube-proxy \
    --field-selector "spec.nodeName=${NODE_NAME}" --no-headers 2>/dev/null | wc -l | tr -d ' ' || echo 1)"
  if [[ "${n}" == "0" ]]; then
    break
  fi
  sleep 1
done

echo "==> installing binaries + config into ${NODE}..."
docker exec "${NODE}" mkdir -p "${CONF_DIR}"
docker cp "${TMP}/config.conf" "${NODE}:${CONF_DIR}/config.conf"
docker cp "${TMP}/kubeconfig.conf" "${NODE}:${CONF_DIR}/kubeconfig.conf"
docker cp "${DLV_HOST_BIN}" "${NODE}:/usr/local/bin/dlv"
docker exec "${NODE}" chmod +x /usr/local/bin/dlv
docker cp "${PROXY_BIN}" "${NODE}:${PROXY_BIN_NODE}"
docker exec "${NODE}" chmod +x "${PROXY_BIN_NODE}"

continue_line=""
if [[ "${DLV_CONTINUE}" == "1" ]]; then
  continue_line="  --continue \\"
  echo "==> dlv --continue"
else
  echo "==> dlv WITHOUT --continue"
fi

docker exec -i "${NODE}" bash -c "cat > ${WRAPPER}" <<EOF
#!/bin/bash
set -euo pipefail
exec /usr/local/bin/dlv exec \\
  --listen=0.0.0.0:${DLV_PORT} \\
  --headless=true \\
  --api-version=2 \\
  --accept-multiclient \\
${continue_line}
  ${PROXY_BIN_NODE} -- \\
  --config=${CONF_DIR}/config.conf \\
  --hostname-override=${NODE_NAME} \\
  -v=4
EOF
docker exec "${NODE}" chmod +x "${WRAPPER}"

docker exec -i "${NODE}" bash -c "cat > /etc/systemd/system/${UNIT}" <<EOF
[Unit]
Description=kube-proxy (local-debug via delve)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Restart=on-failure
RestartSec=2
LimitNOFILE=65535
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_SYS_ADMIN
ExecStart=${WRAPPER}

[Install]
WantedBy=multi-user.target
EOF

docker exec "${NODE}" systemctl daemon-reload
docker exec "${NODE}" systemctl enable "${UNIT}" >/dev/null
docker exec "${NODE}" systemctl restart "${UNIT}"
sleep 1

echo "==> unit: $(docker exec "${NODE}" systemctl is-active "${UNIT}" 2>/dev/null || echo unknown)"
echo "==> node dlv: $(docker exec "${NODE}" /usr/local/bin/dlv version | head -n 2 | tr '\n' ' ')"
echo "    Attach: 127.0.0.1:${DLV_PORT} (need kind extraPortMappings 56270; recreate cluster if missing)"
echo "    Logs: docker exec -it ${NODE} journalctl -u ${UNIT} -f"
echo "    Restore: ${SCRIPT_DIR}/restore-kube-proxy-debug.sh --node ${NODE}"
if ! docker exec "${NODE}" systemctl is-active "${UNIT}" >/dev/null 2>&1; then
  echo "WARNING: unit not active; recent logs:" >&2
  docker exec "${NODE}" journalctl -u "${UNIT}" -n 40 --no-pager >&2 || true
fi
