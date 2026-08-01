# 本地 Debug kube-scheduler

用 **kind 集群 + 本机 kube-scheduler** 调试调度逻辑，避免与集群内自带 scheduler 冲突。

相关文件：

| 文件 | 说明 |
|------|------|
| [`../k8s-debug-kind.yaml`](../k8s-debug-kind.yaml) | 公共 kind 集群定义（2 节点） |
| [`../k8s-debug.kubeconfig`](../k8s-debug.kubeconfig) | 本地 kubeconfig（gitignore，需自行导出） |
| [`run-local-scheduler.sh`](run-local-scheduler.sh) | 命令行启动本地 scheduler |
| [`.vscode/launch.json`](../../.vscode/launch.json) | Cursor / VS Code 调试配置 |
| [`../kubelet/README.md`](../kubelet/README.md) | 同集群下的 kubelet 调试（可并存） |

公共步骤（建集群）见 [`../README.md`](../README.md)。

---

## 1. 前置条件

- Docker（或 OrbStack 等兼容环境）
- [kind](https://kind.sigs.k8s.io/)（建议 ≥ 0.20）
- kubectl、Go（与本仓库一致）
- 本机架构：当前配置使用 **linuxarm64** 节点镜像

---

## 2. 创建 kind 集群

```bash
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

kubectl --context kind-k8s-debug get nodes -o wide
# 期望：k8s-debug-control-plane、k8s-debug-worker 均为 Ready
```

说明：

- 集群名：`k8s-debug`，context：`kind-k8s-debug`
- control-plane 通过 `taints: []` 去掉默认 `NoSchedule`

若集群已创建、需要临时去污点：

```bash
kubectl --context kind-k8s-debug taint nodes k8s-debug-control-plane \
  node-role.kubernetes.io/control-plane:NoSchedule-
```

---

## 3. 停掉集群内 kube-scheduler

kind 的 scheduler 是静态 Pod，必须挪走 manifest，否则会与本地进程抢调度。

```bash
# 禁用
docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/manifests/kube-scheduler.yaml \
     /etc/kubernetes/kube-scheduler.yaml.bak

# 确认已消失
kubectl --context kind-k8s-debug -n kube-system get pods -l component=kube-scheduler
# 期望：No resources found
```

恢复集群内 scheduler：

```bash
docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/kube-scheduler.yaml.bak \
     /etc/kubernetes/manifests/kube-scheduler.yaml
```

---

## 4. 启动本地 kube-scheduler

### 方式 A：脚本（快速验证）

```bash
chmod +x local-debug/scheduler/run-local-scheduler.sh
./local-debug/scheduler/run-local-scheduler.sh
```

要点：

- `--leader-elect=false`：单实例本地调试，避免抢 leader
- `-v=4`：便于看到 Filter / Score / 调度日志
- kubeconfig 默认：`local-debug/k8s-debug.kubeconfig`

### 方式 B：Cursor / VS Code Debug（断点）

`.vscode/launch.json` 中配置 **Debug kube-scheduler (kind k8s-debug)**，kubeconfig 路径为：

`${workspaceFolder}/local-debug/k8s-debug.kubeconfig`

推荐断点：

- `pkg/scheduler/schedule_one.go`：`ScheduleOne` / `schedulePod` / `schedulingCycle`
- `pkg/scheduler/framework/runtime/framework.go`：`RunFilterPluginsWithNominatedPods` / `addGENominatedPods`
- `pkg/scheduler/framework/plugins/defaultpreemption/`：抢占 PostFilter

操作：选择该配置 → F5。

---

## 5. 验证调度是否走本地进程

```bash
export KUBECONFIG=local-debug/k8s-debug.kubeconfig
kubectl --context kind-k8s-debug run nginx --image=nginx --restart=Never

kubectl --context kind-k8s-debug get pod nginx -o wide
kubectl --context kind-k8s-debug describe pod nginx
```

预期：

- Pod 变为 `Running` 且有 `NODE`
- 本地 scheduler 日志出现 `Attempting to schedule pod` 等输出
- Events 中 `Successfully assigned` 来自本地进程

调试抢占时可创建不同 priority 的 Pod，观察 `nominatedNodeName` 与 PostFilter 行为。

---

## 6. 自定义插件（可选）

1. 自定义 `main`，通过 `app.WithPlugin("Demo", New)` 注册
2. 准备 `KubeSchedulerConfiguration`，在 `profiles[].plugins` / `pluginConfig` 中启用
3. 启动时加 `--config=/path/to/scheduler-config.yaml`
4. Pod 设置 `spec.schedulerName` 与 profile 中的 `schedulerName` 一致

插件 `args` 在工厂函数里用 `runtime.DecodeInto` 解析（未注册到 scheme 时为 `*runtime.Unknown`）。

---

## 7. 清理

```bash
# 停本地 scheduler（Ctrl+C / 停止 Debug）

# 可选：恢复集群内 scheduler
docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/kube-scheduler.yaml.bak \
     /etc/kubernetes/manifests/kube-scheduler.yaml

# 删除集群
kind delete cluster --name k8s-debug
```

---

## 8. 常见问题

| 现象 | 处理 |
|------|------|
| Pod 一直 Pending | 确认集群内 scheduler 已停；本地进程已启动且无报错 |
| `leaderelection lost` / 不调度 | 加 `--leader-elect=false` |
| 两个 scheduler 抢调度 | 再次确认 `/etc/kubernetes/manifests/` 下无 `kube-scheduler.yaml` |
| kubeconfig 找不到 | `kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig` |
| arm64 镜像拉不动 | 检查镜像地址与本机架构是否匹配 |

---

## 9. 一键流程摘要

```bash
# 1) 建集群
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig

# 2) 停掉集群内 scheduler
docker exec k8s-debug-control-plane \
  mv /etc/kubernetes/manifests/kube-scheduler.yaml \
     /etc/kubernetes/kube-scheduler.yaml.bak
# 恢复集群内 scheduler
# docker exec k8s-debug-control-plane mv /etc/kubernetes/kube-scheduler.yaml.bak /etc/kubernetes/manifests/kube-scheduler.yaml

# 3) 本地跑 / Debug
./local-debug/scheduler/run-local-scheduler.sh
# 或：Cursor 选 "Debug kube-scheduler (kind k8s-debug)" → F5

# 4) 验证
kubectl --context kind-k8s-debug run nginx-test-scheduler --image=nginx --restart=Never
kubectl --context kind-k8s-debug get pod nginx-test-scheduler -o wide
```
