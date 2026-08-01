# 本地 Debug kube-proxy（kind）

可以。kube-proxy 是 **DaemonSet**，要改节点 iptables/nft，**不能**在 macOS 上 `go run`。做法与 kubelet 类似：在 **worker** 上排除 DS Pod，用本仓库二进制 + Delve 经 systemd 拉起。

相关文件：

| 文件 | 说明 |
|------|------|
| [`../k8s-debug-kind.yaml`](../k8s-debug-kind.yaml) | worker 映射 dlv `56270` |
| [`sync-kube-proxy-debug.sh`](sync-kube-proxy-debug.sh) | 编译、排挤 DS、systemd+dlv |
| [`restore-kube-proxy-debug.sh`](restore-kube-proxy-debug.sh) | 停 debug unit，恢复 DS |
| [`.vscode/launch.json`](../../.vscode/launch.json) | Attach kube-proxy |

---

## 1. 注意

- 默认只在 **`k8s-debug-worker`** 上 debug；control-plane 上仍跑原版 DS Pod
- 需要 kind 配置暴露 **56270**（旧集群需重建）
- sync 会给节点打 label `local-debug.kubernetes.io/kube-proxy=debug`，并给 DS 加 affinity 避开该节点

---

## 2. 进入 debug

```bash
# 若没有 56270 映射先重建集群
# kind delete cluster --name k8s-debug
# kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
# kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

chmod +x local-debug/kube-proxy/*.sh
./local-debug/kube-proxy/sync-kube-proxy-debug.sh

nc -vz 127.0.0.1 56270
docker exec k8s-debug-worker systemctl is-active kube-proxy-debug
```

Cursor 选 **Attach kube-proxy (kind k8s-debug-worker)** → F5。

推荐断点：

- `pkg/proxy/iptables/proxier.go`：`syncProxyRules` / `SyncLoop`
- `pkg/proxy/config/config.go`：Service/EndpointSlice 变更
- `cmd/kube-proxy/app/server.go`：启动与模式选择

验证（造 Service，触发规则同步）：

```bash
kubectl --context kind-k8s-debug create deployment proxy-probe --image=nginx --replicas=1
kubectl --context kind-k8s-debug expose deploy proxy-probe --port=80 --name=proxy-probe
kubectl --context kind-k8s-debug get svc proxy-probe -o wide
# 断点应能停在 syncProxyRules 一带
```

日志：

```bash
docker exec -it k8s-debug-worker journalctl -u kube-proxy-debug -f
```

---

## 3. 恢复

```bash
./local-debug/kube-proxy/restore-kube-proxy-debug.sh
kubectl --context kind-k8s-debug -n kube-system get pods -l k8s-app=kube-proxy -o wide
```

---

## 4. 常见问题

| 现象 | 处理 |
|------|------|
| 连不上 56270 | 重建集群以应用 port mapping |
| unit 起不来 | `journalctl -u kube-proxy-debug`；权限 / iptables 模块 |
| DS Pod 仍在 worker | label / affinity 是否打上；`kubectl get po -n kube-system -l k8s-app=kube-proxy -o wide` |
| 与 kubelet debug 同节点 | 可以：kubelet=56268，kube-proxy=56270 |
| `server: connection refused` | 节点内 kubeconfig 应指向 control-plane IP:6443（脚本已改写） |

---

## 5. 一键摘要

```bash
./local-debug/kube-proxy/sync-kube-proxy-debug.sh
# Attach kube-proxy → F5
./local-debug/kube-proxy/restore-kube-proxy-debug.sh
```

备注：debug **启动流程**时用 `./local-debug/kube-proxy/sync-kube-proxy-debug.sh --no-continue`，进程会停在入口等 IDE attach 后再跑；挂起期间该节点规则不更新。默认带 `--continue`，适合 attach 后断 sync 路径。