# 本地 Debug kubelet（kind）

在 **kind 节点内** 用本仓库编译的 kubelet + Delve，从 Cursor / VS Code 远程断点调试。

与 `kube-scheduler` 不同：kubelet **不能** 在宿主机（macOS）上直接对 kind 跑起来——它依赖节点上的 containerd、cgroup、CNI、证书与 hostPath。正确做法是：交叉编译 → 拷进 kind 节点 → 用 `dlv` 包一层 → IDE remote attach。

相关文件：

| 文件 | 说明 |
|------|------|
| [`../k8s-debug-kind.yaml`](../k8s-debug-kind.yaml) | 公共 kind 集群（worker 暴露 dlv `56268`） |
| [`../k8s-debug.kubeconfig`](../k8s-debug.kubeconfig) | 本地 kubeconfig（gitignore，需自行导出） |
| [`sync-kubelet-debug.sh`](sync-kubelet-debug.sh) | 编译并同步 kubelet，以 dlv 重启 |
| [`restore-kubelet-debug.sh`](restore-kubelet-debug.sh) | 去掉 dlv，恢复节点原版 kubelet |
| [`.vscode/launch.json`](../../.vscode/launch.json) | Cursor / VS Code attach 配置 |
| [`../scheduler/README.md`](../scheduler/README.md) | 同集群下的 scheduler 调试（可并存） |

公共步骤（建集群）见 [`../README.md`](../README.md)。

---

## 1. 前置条件

- Docker（或 OrbStack 等兼容环境）
- [kind](https://kind.sigs.k8s.io/)（建议 ≥ 0.20）
- kubectl、Go（与本仓库一致）
- 本机已安装 [Delve](https://github.com/go-delve/delve)（交叉编译 linux 版 `dlv`）：`go install github.com/go-delve/delve/cmd/dlv@latest`
- 本机架构：当前配置使用 **linuxarm64** 节点镜像（Apple Silicon → `linux/arm64`）

说明：`sync-kubelet-debug.sh` 用 `go build` 交叉编译，**不依赖** macOS 上的 bash ≥4.2。若改用 `make all WHAT=cmd/kubelet`，需先 `brew install bash`，并保证 Homebrew 的 `bash` 在 PATH 里排在 `/bin/bash` 前面。

---

## 2. 创建 kind 集群

```bash
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

kubectl --context kind-k8s-debug get nodes -o wide
# 确认端口：docker ps --filter name=k8s-debug-worker
# 应看到 127.0.0.1:56268->56268/tcp
```

说明：

- 默认在 **worker** 上调试 kubelet（避免搞挂 control-plane 上的 apiserver）
- 若集群已创建且没有 `56268` 映射：重建集群，或用节点容器 IP 直连（见 §8）

---

## 3. 原理与目标节点

kind 节点里 kubelet 由 systemd 管理。调试时：

1. 停掉默认 `kubelet.service`
2. 安装 linux 版 `dlv` 到 `/usr/local/bin/dlv`
3. drop-in 把 `ExecStart` 改成 `dlv exec /usr/bin/kubelet -- <原参数>`
4. 本机构建的 debug kubelet 覆盖 `/usr/bin/kubelet`
5. IDE attach `127.0.0.1:56268`

默认目标容器：`k8s-debug-worker`。

---

## 4. 一键同步并启动（推荐）

```bash
chmod +x local-debug/kubelet/sync-kubelet-debug.sh

# 默认：打到 k8s-debug-worker，dlv 带 --continue
./local-debug/kubelet/sync-kubelet-debug.sh

# 指定节点 / 架构
./local-debug/kubelet/sync-kubelet-debug.sh --node k8s-debug-worker --arch arm64

# 需要断在很早的初始化路径时去掉 --continue
./local-debug/kubelet/sync-kubelet-debug.sh --no-continue
```

脚本要点：

- `go build -gcflags='all=-N -l'`：便于断点
- `GOOS=linux GOARCH=arm64 CGO_ENABLED=0`：产出 kind 节点可执行文件
- 二进制：`_output/local/bin/linux/arm64/kubelet`
- drop-in：`/etc/systemd/system/kubelet.service.d/99-delve.conf`
- **参数顺序必须是** `dlv exec [flags] /usr/bin/kubelet -- ...`（`--continue` 不能写在 `exec` 前面）

日志 / 端口：

```bash
docker exec -it k8s-debug-worker journalctl -u kubelet -f
docker exec k8s-debug-worker ss -lntp | grep 56268
nc -vz 127.0.0.1 56268
docker exec k8s-debug-worker systemctl is-active kubelet   # 期望 active
```

---

## 5. 手动步骤（理解用）

### 5.1 编译 kubelet（debug）

```bash
mkdir -p _output/local/bin/linux/arm64
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 \
  go build -gcflags='all=-N -l' -o _output/local/bin/linux/arm64/kubelet ./cmd/kubelet
```

### 5.2 准备节点上的 dlv

```bash
GOOS=linux GOARCH=arm64 go install github.com/go-delve/delve/cmd/dlv@latest
docker cp "$(go env GOPATH)/bin/linux_arm64/dlv" k8s-debug-worker:/usr/local/bin/dlv
docker exec k8s-debug-worker chmod +x /usr/local/bin/dlv
```

### 5.3 替换 kubelet 并包一层 dlv

```bash
docker exec k8s-debug-worker systemctl stop kubelet
docker cp _output/local/bin/linux/arm64/kubelet k8s-debug-worker:/usr/bin/kubelet
docker exec k8s-debug-worker chmod +x /usr/bin/kubelet

docker exec k8s-debug-worker bash -c 'mkdir -p /etc/systemd/system/kubelet.service.d && cat > /etc/systemd/system/kubelet.service.d/99-delve.conf <<EOF
[Service]
ExecStart=
ExecStart=/usr/local/bin/dlv exec --listen=0.0.0.0:56268 --headless=true --api-version=2 --accept-multiclient --continue /usr/bin/kubelet -- \$KUBELET_KUBECONFIG_ARGS \$KUBELET_CONFIG_ARGS \$KUBELET_KUBEADM_ARGS \$KUBELET_EXTRA_ARGS
EOF'

docker exec k8s-debug-worker systemctl daemon-reload
docker exec k8s-debug-worker systemctl start kubelet
```

恢复非 debug（推荐脚本，见 §10）：

```bash
./local-debug/kubelet/restore-kubelet-debug.sh
```

---

## 6. Cursor / VS Code 断点调试

使用 launch 配置 **Attach kubelet (kind k8s-debug-worker)**（`debugAdapter: dlv-dap`）。失败时可试 **Attach kubelet legacy**。

首次或协议错误时强制重装 dlv：

```bash
./local-debug/kubelet/sync-kubelet-debug.sh --force-dlv
docker exec k8s-debug-worker /usr/local/bin/dlv version
# 期望 Version >= 1.7.3，且为 linux ELF
```

弹窗 *Expected to connect to external `dlv --headless` server @ v1.7.3 or later via DAP* 是 **提示不是报错**（dlv ≥ 1.7.3 可点 Don't Show Again）。只有同时出现 `invalid character 'C'` 且会话断开，才说明协议/二进制有问题。

推荐断点：

- `cmd/kubelet/app/server.go`
- `pkg/kubelet/kubelet.go`：`syncLoop` / `HandlePodAdditions`
- `pkg/kubelet/pod_workers.go`
- `pkg/kubelet/kuberuntime/`
- `pkg/kubelet/volumemanager/`

操作：sync → 打断点 → Attach → F5 → 另开终端造负载。

---

## 7. 验证

```bash
export KUBECONFIG=local-debug/k8s-debug.kubeconfig
kubectl --context kind-k8s-debug run nginx --image=nginx --restart=Never \
  --overrides='{"spec":{"nodeName":"k8s-debug-worker"}}'

kubectl --context kind-k8s-debug get pod nginx -o wide
```

预期：Pod 在 `k8s-debug-worker`，IDE 在断点停住。

---

## 8. 无端口映射时的备选连接

```bash
IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' k8s-debug-worker)
# launch.json 的 host 改为该 IP，port 仍为 56268
```

OrbStack / Docker Desktop 下优先用 kind `extraPortMappings`。

---

## 9. 与本地 scheduler 联调

同一 `k8s-debug` 集群可同时：按 [`../scheduler/README.md`](../scheduler/README.md) Debug scheduler，按本文 Debug kubelet。互不影响。

---

## 10. 恢复非 debug kubelet / 清理

调试结束后，先断开 IDE Attach，再恢复：

```bash
# 推荐：一键去掉 dlv，并还原 sync 时备份的原版二进制
./local-debug/kubelet/restore-kubelet-debug.sh
# 指定节点：
# ./local-debug/kubelet/restore-kubelet-debug.sh --node k8s-debug-worker
```

脚本会：

1. 删除 `/etc/systemd/system/kubelet.service.d/99-delve.conf`
2. 从 `/usr/bin/kubelet.kind-orig` 还原 `/usr/bin/kubelet`（由 `sync-kubelet-debug.sh` 首次替换前自动备份）
3. 若无备份，尝试从 `k8s-debug-control-plane` 拷贝（control-plane 未处于 dlv 调试时）
4. `daemon-reload` + `restart kubelet`

等价手动命令：

```bash
docker exec k8s-debug-worker systemctl stop kubelet
docker exec k8s-debug-worker rm -f /etc/systemd/system/kubelet.service.d/99-delve.conf
docker exec k8s-debug-worker cp -f /usr/bin/kubelet.kind-orig /usr/bin/kubelet
docker exec k8s-debug-worker systemctl daemon-reload
docker exec k8s-debug-worker systemctl start kubelet
docker exec k8s-debug-worker /usr/bin/kubelet --version
```

若既无备份、control-plane 也不可用，只能重建集群拿回镜像自带 kubelet：

```bash
kind delete cluster --name k8s-debug
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
```

---

## 11. 常见问题

| 现象 | 处理 |
|------|------|
| 节点 NotReady | 无 `--continue` 且未 attach；或看 `journalctl -u kubelet` |
| IDE 报 DAP / `invalid character 'C'` | `./local-debug/kubelet/sync-kubelet-debug.sh --force-dlv`；或用 legacy attach |
| `unknown command "/usr/bin/kubelet"` | 必须是 `dlv exec [flags] /usr/bin/kubelet`；`--skip-build` 重跑脚本 |
| 连不上 `56268` | 检查端口映射；`systemctl is-active kubelet` 应为 `active` |
| 断点无效 | 确认 `-N -l`；检查 `substitutePath`；重新 sync |
| `exec format error` | 架构须匹配（arm64 → `linux/arm64`） |
| 改代码不生效 | 重新跑 `sync-kubelet-debug.sh` |

---

## 12. 一键流程摘要

```bash
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

./local-debug/kubelet/sync-kubelet-debug.sh

# 恢复原始kubelet
# ./local-debug/kubelet/restore-kubelet-debug.sh

# Cursor 选 "Attach kubelet (kind k8s-debug-worker)" → F5

kubectl --context kind-k8s-debug run nginx --image=nginx --restart=Never \
  --overrides='{"spec":{"nodeName":"k8s-debug-worker"}}'

kubectl --context kind-k8s-debug apply -f local-debug/nginx.yaml
```

备注：debug **启动流程**时用 `./local-debug/kubelet/sync-kubelet-debug.sh --no-continue`，进程会停在入口等 IDE attach 后再跑；挂起期间节点可能 NotReady。默认带 `--continue`，适合 attach 后断业务路径。