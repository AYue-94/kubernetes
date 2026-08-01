#!/usr/bin/env bash
# Build debug kube-apiserver, run it under dlv on the kind control-plane (replaces static Pod).
# See local-debug/apiserver/README.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DEBUG="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NODE="k8s-debug-control-plane"
ARCH="$(uname -m)"
DLV_CONTINUE=1
DLV_PORT=56269
SKIP_BUILD=0
FORCE_DLV=0
MANIFEST="/etc/kubernetes/manifests/kube-apiserver.yaml"
MANIFEST_BAK="/etc/kubernetes/kube-apiserver.yaml.bak"
UNIT="kube-apiserver-debug.service"
APISERVER_BIN_NODE="/usr/local/bin/kube-apiserver-debug"
WRAPPER="/usr/local/bin/kube-apiserver-debug-run.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Replace kind's kube-apiserver static Pod with a host-network systemd unit under delve.
API will be briefly unavailable while switching.

Options:
  --node NAME       kind node (default: k8s-debug-control-plane)
  --arch ARCH       target GOARCH: arm64|amd64 (default: host arch)
  --port PORT       dlv listen port (default: 56269)
  --no-continue     omit dlv --continue (API stays down until IDE attach)
  --skip-build      only sync existing binary + restart under dlv
  --force-dlv       always reinstall latest linux dlv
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
  echo "kind node '${NODE}' not found; create cluster first:" >&2
  echo "  kind create cluster --config ${LOCAL_DEBUG}/k8s-debug-kind.yaml --wait 5m" >&2
  exit 1
fi

APISERVER_BIN="${REPO_ROOT}/_output/local/bin/linux/${ARCH}/kube-apiserver"
GOPATH_DIR="$(go env GOPATH)"
DLV_HOST_BIN="${GOPATH_DIR}/bin/linux_${ARCH}/dlv"

if [[ "${SKIP_BUILD}" != "1" ]]; then
  echo "==> building kube-apiserver (linux/${ARCH}, -N -l)..."
  mkdir -p "$(dirname "${APISERVER_BIN}")"
  cd "${REPO_ROOT}"
  GOOS=linux GOARCH="${ARCH}" CGO_ENABLED=0 \
    go build -gcflags="all=-N -l" -o "${APISERVER_BIN}" ./cmd/kube-apiserver
else
  echo "==> skip build; using existing ${APISERVER_BIN}"
fi

if [[ ! -x "${APISERVER_BIN}" ]]; then
  echo "missing executable: ${APISERVER_BIN}" >&2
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

ADV_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${NODE}")"
if [[ -z "${ADV_IP}" ]]; then
  echo "failed to resolve advertise IP for ${NODE}" >&2
  exit 1
fi
echo "==> advertise-address=${ADV_IP}"

CONT_ARGS=()
if [[ "${DLV_CONTINUE}" == "1" ]]; then
  echo "==> dlv --continue (API should come back before attach)"
else
  echo "==> dlv WITHOUT --continue (API down until IDE attach)"
fi

echo "==> installing binaries into ${NODE}..."
docker cp "${DLV_HOST_BIN}" "${NODE}:/usr/local/bin/dlv"
docker exec "${NODE}" chmod +x /usr/local/bin/dlv
docker cp "${APISERVER_BIN}" "${NODE}:${APISERVER_BIN_NODE}"
docker exec "${NODE}" chmod +x "${APISERVER_BIN_NODE}"

# Wrapper keeps systemd ExecStart simple; dlv flag order: exec [flags] binary -- args
continue_line=""
if [[ "${DLV_CONTINUE}" == "1" ]]; then
  continue_line="  --continue \\"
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
  ${APISERVER_BIN_NODE} -- \\
  --advertise-address=${ADV_IP} \\
  --allow-privileged=true \\
  --authorization-mode=Node,RBAC \\
  --client-ca-file=/etc/kubernetes/pki/ca.crt \\
  --enable-admission-plugins=NodeRestriction \\
  --enable-bootstrap-token-auth=true \\
  --etcd-cafile=/etc/kubernetes/pki/etcd/ca.crt \\
  --etcd-certfile=/etc/kubernetes/pki/apiserver-etcd-client.crt \\
  --etcd-keyfile=/etc/kubernetes/pki/apiserver-etcd-client.key \\
  --etcd-servers=https://127.0.0.1:2379 \\
  --kubelet-client-certificate=/etc/kubernetes/pki/apiserver-kubelet-client.crt \\
  --kubelet-client-key=/etc/kubernetes/pki/apiserver-kubelet-client.key \\
  --kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname \\
  --proxy-client-cert-file=/etc/kubernetes/pki/front-proxy-client.crt \\
  --proxy-client-key-file=/etc/kubernetes/pki/front-proxy-client.key \\
  --requestheader-allowed-names=front-proxy-client \\
  --requestheader-client-ca-file=/etc/kubernetes/pki/front-proxy-ca.crt \\
  --requestheader-extra-headers-prefix=X-Remote-Extra- \\
  --requestheader-group-headers=X-Remote-Group \\
  --requestheader-username-headers=X-Remote-User \\
  --secure-port=6443 \\
  --service-account-issuer=https://kubernetes.default.svc.cluster.local \\
  --service-account-key-file=/etc/kubernetes/pki/sa.pub \\
  --service-account-signing-key-file=/etc/kubernetes/pki/sa.key \\
  --service-cluster-ip-range=10.96.0.0/16 \\
  --tls-cert-file=/etc/kubernetes/pki/apiserver.crt \\
  --tls-private-key-file=/etc/kubernetes/pki/apiserver.key \\
  -v=4
EOF
docker exec "${NODE}" chmod +x "${WRAPPER}"

# Disable static Pod (kubelet will tear it down).
# Do NOT use kubectl here: API is already down, and with pipefail the script would exit
# before creating the debug unit (leaving the cluster with no apiserver at all).
if docker exec "${NODE}" test -f "${MANIFEST}"; then
  echo "==> moving static Pod manifest aside (API briefly down)..."
  docker exec "${NODE}" mv "${MANIFEST}" "${MANIFEST_BAK}"
elif docker exec "${NODE}" test -f "${MANIFEST_BAK}"; then
  echo "==> static Pod already disabled (${MANIFEST_BAK} present)"
else
  echo "WARNING: neither ${MANIFEST} nor ${MANIFEST_BAK} found; continuing" >&2
fi

echo "==> waiting for static Pod container to exit..."
for _ in $(seq 1 30); do
  # crictl works without apiserver
  n="$(docker exec "${NODE}" crictl pods --name kube-apiserver -q 2>/dev/null | wc -l | tr -d ' ' || echo 0)"
  if [[ "${n}" == "0" ]]; then
    break
  fi
  sleep 1
done

docker exec -i "${NODE}" bash -c "cat > /etc/systemd/system/${UNIT}" <<EOF
[Unit]
Description=kube-apiserver (local-debug via delve)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Restart=on-failure
RestartSec=2
LimitNOFILE=65535
ExecStart=${WRAPPER}

[Install]
WantedBy=multi-user.target
EOF

docker exec "${NODE}" systemctl daemon-reload
docker exec "${NODE}" systemctl enable "${UNIT}" >/dev/null
docker exec "${NODE}" systemctl restart "${UNIT}"

echo "==> waiting for API..."
if [[ ! -f "${LOCAL_DEBUG}/k8s-debug.kubeconfig" ]]; then
  kind get kubeconfig --name k8s-debug > "${LOCAL_DEBUG}/k8s-debug.kubeconfig"
fi
export KUBECONFIG="${LOCAL_DEBUG}/k8s-debug.kubeconfig"
ok=0
for _ in $(seq 1 60); do
  if kubectl --context kind-k8s-debug get --raw=/readyz >/dev/null 2>&1; then
    ok=1
    break
  fi
  sleep 1
done

echo "==> node dlv: $(docker exec "${NODE}" /usr/local/bin/dlv version | head -n 2 | tr '\n' ' ')"
echo "==> unit: $(docker exec "${NODE}" systemctl is-active "${UNIT}" 2>/dev/null || echo unknown)"
if [[ "${ok}" == "1" ]]; then
  echo "==> API /readyz: ok"
else
  echo "==> API /readyz: NOT ready yet (check journal / attach if --no-continue)"
  echo "    docker exec -it ${NODE} journalctl -u ${UNIT} -n 80 --no-pager"
fi
echo "    Attach: 127.0.0.1:${DLV_PORT} (kind extraPortMappings 56269; recreate cluster if missing)"
echo "    Restore: ${SCRIPT_DIR}/restore-apiserver-debug.sh"
echo "    Logs: docker exec -it ${NODE} journalctl -u ${UNIT} -f"
