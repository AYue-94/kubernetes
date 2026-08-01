# 本地 Debug（kind）

个人/本地开发用的调试材料，与上游 `hack/` 分离，按组件分目录。

```
local-debug/
├── README.md
├── k8s-debug-kind.yaml
├── k8s-debug.kubeconfig          # gitignore
├── scheduler/                    # 本机进程
├── controller-manager/           # 本机进程
├── apiserver/                    # 节点内 dlv（control-plane）
├── kubelet/                      # 节点内 dlv（worker）
└── kube-proxy/                   # 节点内 dlv（worker）
```

## 公共：创建 kind 集群

```bash
kind create cluster --config local-debug/k8s-debug-kind.yaml --wait 5m
kind get kubeconfig --name k8s-debug > local-debug/k8s-debug.kubeconfig
kubectl --context kind-k8s-debug get nodes -o wide
```

端口映射：

| 端口 | 用途 |
|------|------|
| kind 随机→6443 | kube-apiserver |
| `127.0.0.1:56269` | apiserver Delve（control-plane） |
| `127.0.0.1:56268` | kubelet Delve（worker） |
| `127.0.0.1:56270` | kube-proxy Delve（worker） |

## 组件

| 组件 | 方式 | 文档 / 脚本 |
|------|------|-------------|
| kube-scheduler | 本机 launch | [scheduler/README.md](scheduler/README.md) |
| kube-controller-manager | 本机 launch | [controller-manager/README.md](controller-manager/README.md) |
| kube-apiserver | 节点内 dlv | [apiserver/README.md](apiserver/README.md) |
| kubelet | 节点内 dlv | [kubelet/README.md](kubelet/README.md) |
| kube-proxy | 节点内 dlv | [kube-proxy/README.md](kube-proxy/README.md) |

依赖节点网络 / iptables / CRI / etcd 的组件走节点内 dlv；scheduler / CM 停静态 Pod 后本机跑。

## IDE

`.vscode/launch.json`：Debug scheduler / CM；Attach apiserver / kubelet / kube-proxy。

## 清理

```bash
./local-debug/apiserver/restore-apiserver-debug.sh
./local-debug/kubelet/restore-kubelet-debug.sh
./local-debug/kube-proxy/restore-kube-proxy-debug.sh
kind delete cluster --name k8s-debug
```
