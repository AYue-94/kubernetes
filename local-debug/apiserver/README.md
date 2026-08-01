# 本地 Debug kube-apiserver（kind）

可以。但 **不要** 像 scheduler/CM 那样在 macOS 本机直跑：apiserver 依赖 control-plane 上的 **etcd（127.0.0.1:2379）**、整套 **PKI**、以及 kind 已经映射好的 **6443**。本目录用与 kubelet 类似的做法——在 **control-plane 节点内** 用本仓库二进制 + Delve 替换静态 Pod。

相关文件：

| 文件 | 说明 |
|------|------|
| [`../k8s-debug-kind.yaml`](../k8s-debug-kind.yaml) | control-plane 映射 dlv `56269` |
| [`sync-apiserver-debug.sh`](sync-apiserver-debug.sh) | 编译、停静态 Pod、systemd+dlv 拉起 |
| [`restore-apiserver-debug.sh`](restore-apiserver-debug.sh) | 停 debug unit，恢复静态 Pod |
| [`.vscode/launch.json`](../../.vscode/launch.json) | Attach kube-apiserver |

公共建集群见 [`../README.md`](../README.md)。

---

## 1. 前置条件

- kind 集群已创建；**control-plane 需暴露 56269**（见 `k8s-debug-kind.yaml`）
- 已有集群若没有该端口：需 `kind delete` 后按新配置重建，或改用容器 IP 连 dlv
- 本机 Go；交叉编译 `linux/arm64`（Apple Silicon）

注意：切换瞬间 **API 会短暂不可用**；默认带 `--continue`，起来后再 attach。`--no-continue` 时要先 attach，否则 API 一直挂起。

---

## 2. 原理

1. 挪走 `/etc/kubernetes/manifests/kube-apiserver.yaml` → 静态 Pod 退出  
2. 把 debug `kube-apiserver` + `dlv` 拷进节点  
3. 用 systemd 单元 `kube-apiserver-debug.service` 跑：  
   `dlv exec … /usr/local/bin/kube-apiserver-debug -- <与 kind 相同的 flags>`  
4. 仍监听节点 `6443`，沿用 kind 的 `127.0.0.1:xxxxx->6443`，**kubeconfig 不用改**  
5. IDE attach `127.0.0.1:56269`

---

## 3. 一键进入 debug

```bash
# 若集群是旧配置（没有 56269），先重建：
# kind delete cluster --name k8s-debug
# kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
# kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

chmod +x local-debug/apiserver/*.sh
./local-debug/apiserver/sync-apiserver-debug.sh

# 确认 API 与端口
kubectl --context kind-k8s-debug get --raw=/readyz
nc -vz 127.0.0.1 56269
docker ps --filter name=k8s-debug-control-plane --format '{{.Ports}}'
```

只换二进制、不重编：

```bash
./local-debug/apiserver/sync-apiserver-debug.sh --skip-build
```

需要断在很早的启动路径：

```bash
./local-debug/apiserver/sync-apiserver-debug.sh --no-continue
# 然后立刻 F5 Attach，否则 API 起不来
```

---

## 4. Cursor Attach

选 **Attach kube-apiserver (kind k8s-debug-control-plane)** → F5。

推荐断点（首次落盘 / 写 etcd）：

- `staging/src/k8s.io/apiserver/pkg/registry/generic/registry/store.go`：`(*Store).create` 内 `e.Storage.Create`（约 534 行）
- `staging/src/k8s.io/apiserver/pkg/storage/etcd3/store.go`：`(*store).Create`（约 274 行；真正 Put 约 317 行 `OptimisticPut`）

验证：

```bash
kubectl --context kind-k8s-debug run probe --image=nginx --restart=Never
# 上述断点应能停住
kubectl --context kind-k8s-debug delete pod probe
```

日志：

```bash
docker exec -it k8s-debug-control-plane journalctl -u kube-apiserver-debug -f
```

---

## 5. 恢复非 debug

```bash
./local-debug/apiserver/restore-apiserver-debug.sh
kubectl --context kind-k8s-debug get --raw=/readyz
kubectl --context kind-k8s-debug -n kube-system get pods -l component=kube-apiserver
```

脚本会：停并删除 `kube-apiserver-debug.service`，把 `kube-apiserver.yaml.bak` 移回 `manifests/`。

---

## 6. 常见问题

| 现象 | 处理 |
|------|------|
| sync 后 API 一直挂 / DAP 连不上 | 常见于旧脚本在挪走静态 Pod 后误用 `kubectl` 等待导致提前退出、**debug unit 未创建**；升级脚本后重跑 `./local-debug/apiserver/sync-apiserver-debug.sh --skip-build`；确认 `systemctl is-active kube-apiserver-debug` 为 `active`，`ss -lntp \| grep 56269` |
| 连不上 56269 | 重建集群以应用 port mapping；或 `docker inspect` 取 IP 改 launch host |
| `unknown command` / dlv 秒退 | 确认 `dlv exec [flags] binary -- args` 顺序；`--force-dlv` |
| etcd 连不上 | 确认 etcd 静态 Pod 仍在；`--etcd-servers=https://127.0.0.1:2379` |
| 恢复失败 | 看是否还有 `.bak`；最干净是 `kind delete` 重建 |
| 与 kubelet debug 一起 | 可以：apiserver=56269（control-plane），kubelet=56268（worker） |

---

## 7. 一键摘要

```bash
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

./local-debug/apiserver/sync-apiserver-debug.sh
# Cursor: Attach kube-apiserver → F5

# 用完恢复
./local-debug/apiserver/restore-apiserver-debug.sh
```

备注：debug **启动流程**时用 `./local-debug/apiserver/sync-apiserver-debug.sh --no-continue`，进程会停在入口等 IDE attach 后再跑；挂起期间整个 API 不可用，需先 Attach。默认带 `--continue`，适合起来后再 attach。