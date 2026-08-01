# 本地 Debug kube-controller-manager

用 **kind 集群 + 本机 kube-controller-manager** 调试控制器逻辑，避免与集群内自带 CM 冲突。

相关文件：

| 文件 | 说明 |
|------|------|
| [`../k8s-debug-kind.yaml`](../k8s-debug-kind.yaml) | 公共 kind 集群定义 |
| [`../k8s-debug.kubeconfig`](../k8s-debug.kubeconfig) | 本地 kubeconfig（gitignore） |
| [`run-local-controller-manager.sh`](run-local-controller-manager.sh) | 命令行启动本地 CM |
| [`sync-pki.sh`](sync-pki.sh) | 从 kind 拉取 CA/SA key（F5 前至少跑一次） |
| [`pki/`](pki/) | 同步下来的证书目录（gitignore） |
| [`.vscode/launch.json`](../../.vscode/launch.json) | Cursor / VS Code 调试配置 |
| [`../scheduler/README.md`](../scheduler/README.md) / [`../kubelet/README.md`](../kubelet/README.md) | 可并存 |

公共步骤（建集群）见 [`../README.md`](../README.md)。

---

## 1. 前置条件

- Docker / OrbStack、kind、kubectl、Go
- 本机架构与 kind 节点镜像匹配（当前文档默认 **linuxarm64**）

---

## 2. 创建 kind 集群

```bash
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig
kubectl --context kind-k8s-debug get nodes -o wide
```

---

## 3. 停掉集群内 kube-controller-manager

静态 Pod，必须挪走 manifest，否则会与本地进程抢 reconcile / leader。

```bash
# 禁用
docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/manifests/kube-controller-manager.yaml \
     /etc/kubernetes/kube-controller-manager.yaml.bak

# 确认已消失
kubectl --context kind-k8s-debug -n kube-system get pods -l component=kube-controller-manager
# 期望：No resources found
```

恢复集群内 CM：

```bash
docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/kube-controller-manager.yaml.bak \
     /etc/kubernetes/manifests/kube-controller-manager.yaml
```

停掉期间：Deployment / ReplicaSet / Job 等不会再被集群内进程调谐，适合本地断点。

---

## 4. 启动本地 kube-controller-manager

### 方式 A：脚本

```bash
chmod +x local-debug/controller-manager/run-local-controller-manager.sh
./local-debug/controller-manager/run-local-controller-manager.sh
```

脚本会：

- 检查集群内 CM 已停
- 从 control-plane 同步 `ca.crt` / `ca.key` / `sa.key` / `front-proxy-ca.crt` 到 `local-debug/controller-manager/pki/`
- `--leader-elect=false`：单实例本地调试
- `--use-service-account-credentials=false`：本机没有 projected SA token
- 默认 `--controllers=*,bootstrapsigner,tokencleaner`（与 kind 接近）

只盯某几个控制器时，在脚本后追加参数（覆盖默认需自己写完整 `--controllers=`）：

```bash
./local-debug/controller-manager/run-local-controller-manager.sh \
  --controllers=deployment,replicaset
```

### 方式 B：Cursor / VS Code Debug

先同步 pki（F5 依赖这些文件）：

```bash
./local-debug/controller-manager/sync-pki.sh
```

再选配置 **Debug kube-controller-manager (kind k8s-debug)** → F5。

首次编译可能要 1–3 分钟。

推荐断点：

- `pkg/controller/deployment/deployment_controller.go`：`syncDeployment`
- `pkg/controller/replicaset/replica_set.go`：sync / manageReplicas
- `pkg/controller/job/job_controller.go`
- `pkg/controller/nodelifecycle/`
- `cmd/kube-controller-manager/app/controllermanager.go`：启动与 controller 注册

---

## 5. 验证是否走本地进程

```bash
export KUBECONFIG=local-debug/k8s-debug.kubeconfig

kubectl --context kind-k8s-debug create deployment nginx-cm --image=nginx --replicas=2
kubectl --context kind-k8s-debug get deploy,rs,pod -l app=nginx-cm -o wide
kubectl --context kind-k8s-debug describe deploy nginx-cm
```

预期：

- ReplicaSet / Pod 被创建并推进
- 本地 / Debug Console 有 deployment / replicaset 相关日志
- 断点能停在 `syncDeployment` 等路径

清理验证资源：

```bash
kubectl --context kind-k8s-debug delete deploy nginx-cm
```

---

## 6. 清理

```bash
# 停本地 CM（Ctrl+C / 停止 Debug）

# 可选：恢复集群内 CM
docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/kube-controller-manager.yaml.bak \
     /etc/kubernetes/manifests/kube-controller-manager.yaml

kind delete cluster --name k8s-debug
```

---

## 7. 常见问题

| 现象 | 处理 |
|------|------|
| Deployment 不滚动 / 不创建 RS | 确认集群内 CM 已停；本地进程已起来；看 Debug Console 报错 |
| `leaderelection lost` | 加 `--leader-elect=false`（脚本默认已加） |
| 两个 CM 抢调谐 | 确认 manifests 下无 `kube-controller-manager.yaml` |
| SA / CSR 相关报错 | 确认 `pki/` 已从 kind 同步；或缩小 `--controllers=` 排除 signing |
| `use service account` 失败 | 保持 `--use-service-account-credentials=false` |
| kubeconfig 找不到 | `kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig` |

---

## 8. 一键流程摘要

```bash
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/manifests/kube-controller-manager.yaml \
     /etc/kubernetes/kube-controller-manager.yaml.bak
# 恢复集群内 CM
# docker exec k8s-debug-control-plane mv /etc/kubernetes/kube-controller-manager.yaml.bak /etc/kubernetes/manifests/kube-controller-manager.yaml
     
./local-debug/controller-manager/sync-pki.sh
./local-debug/controller-manager/run-local-controller-manager.sh
# 或：Cursor 选 "Debug kube-controller-manager (kind k8s-debug)" → F5

kubectl --context kind-k8s-debug create deployment nginx-cm --image=nginx --replicas=2
kubectl --context kind-k8s-debug get deploy,rs,pod -l app=nginx-cm
```
