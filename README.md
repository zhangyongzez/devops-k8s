# K8s / K3s 一键部署脚本

一套脚本覆盖集群全生命周期：单节点/多节点部署、扩缩容、卸载、应用滚动发布与回滚、可选监控组件。

> **第一次使用？** 直接看 [部署手册](docs/deployment.md) —— 从"怎么传到服务器"开始讲起。

## 快速开始

### 前提：离线包已就绪

`offline/` 目录必须包含（总计约 780 MB）：

| 引擎 | 必需文件 | 大小 |
|---|---|---|
| k3s | `k3s`、`k3s-airgap-images-amd64.tar` | 78M + 178M |
| kubeadm | `bin/` 下 7 个二进制、`k8s-images/` 下 7 个镜像 | 358M + 345M |

检查是否齐全：

```bash
./deploy.sh precheck          # 会检查离线包完整性
```

缺失时重新构建：

```bash
./scripts/build-offline.sh                    # k3s
python3 scripts/pull-k8s-binaries.py          # kubeadm 二进制
python3 scripts/pull-k8s-images.py            # kubeadm 镜像
```

### 部署

```bash
# 1. 环境检查
./deploy.sh precheck

# 2. 单节点部署（约 10 秒）
./deploy.sh install --mode single

# 3. 查看状态
./deploy.sh status
```

## 三种典型场景

### 场景一：开发测试（单节点）

```bash
./deploy.sh install --mode single --engine k3s
./deploy.sh status
# 用完卸载
./deploy.sh uninstall
```

### 场景二：三节点一键部署

```bash
# 1. 编辑节点清单
cat > config/cluster.yaml <<'EOF'
cluster:
  name: prod-mes
  mode: multi
nodes:
  - ip: 10.12.8.151
    role: server
  - ip: 10.12.8.152
    role: agent
  - ip: 10.12.8.153
    role: agent
EOF

# 2. 配置 SSH 免密（主控机到各节点）
ssh-keygen -t rsa -N '' -f ~/.ssh/id_rsa
for ip in 10.12.8.151 10.12.8.152 10.12.8.153; do
  ssh-copy-id root@$ip
done

# 3. 一条命令部署
./deploy.sh install -c config/cluster.yaml
```

### 场景三：内网离线分段部署

```bash
# 有外网的机器上：构建离线包
./scripts/build-offline.sh --arch amd64

# 复制 offline/ 到所有内网机器，然后：

# --- server 节点 ---
./deploy.sh install --mode single --role server --offline
# 输出会给出 agent 加入命令和 token

# --- agent 节点（每台）---
./deploy.sh join --server https://10.0.0.1:6443 --token K10xxxx
```

## 常用命令

| 命令 | 说明 |
|---|---|
| `./deploy.sh precheck` | 仅环境检查 |
| `./deploy.sh install` | 部署集群 |
| `./deploy.sh join` | 分段模式加入节点 |
| `./deploy.sh status` | 集群状态 |
| `./deploy.sh doctor` | 健康诊断 |
| `./deploy.sh scale --add` | 追加节点 |
| `./deploy.sh scale --remove --node-ip X` | 下线节点 |
| `./deploy.sh uninstall` | 卸载 |
| `./deploy.sh app deploy` | 应用发布 |
| `./deploy.sh app rollback` | 应用回滚 |
| `./deploy.sh app status` | 应用状态 |
| `./deploy.sh backup` | 集群备份 |
| `./deploy.sh kubeconfig` | 导出 kubeconfig |
| `./deploy.sh logs` | 导出日志包 |

## 应用发布

```bash
# 首次部署
./deploy.sh app deploy --manifest ./manifests/app.yaml -n prod

# 滚动更新镜像
./deploy.sh app deploy --manifest ./manifests/app.yaml -n prod \
  --image myapp --tag v1.2.3

# 发布失败自动回滚（默认开启）
# 查看历史
./deploy.sh app history -n prod

# 手动回滚
./deploy.sh app rollback -n prod
./deploy.sh app rollback -n prod --to 2
```

## 可选组件

```bash
# 部署时一并安装
./deploy.sh install --with-metrics --with-dashboard --with-logs

# 已部署集群追加安装
./deploy.sh install --with-dashboard --force

# 查看组件状态
./deploy.sh status
```

组件说明：

| 组件 | 镜像 | 说明 |
|---|---|---|
| metrics-server | registry.k8s.io/metrics-server | `kubectl top` 与 HPA 依赖 |
| Prometheus | quay.io/prometheus/prometheus | 指标存储，保留 7 天 |
| Grafana | grafana/grafana | 看板，NodePort 30300 |
| Loki | grafana/loki | 日志存储 |
| Promtail | grafana/promtail | 日志采集 DaemonSet |

## 配置优先级

```
命令行参数 > 环境变量 > 配置文件 > 预置模板 > 脚本默认值
```

- 环境变量格式：`DK_MODE=multi`、`DK_POD_CIDR=10.244.0.0/16`
- 生效配置每次落盘到 `reports/effective-config.yaml`

## 输出产物

| 文件 | 说明 |
|---|---|
| `logs/deploy-<ts>.log` | 全量运行日志（已脱敏） |
| `reports/effective-config.yaml` | 最终生效配置 |
| `reports/precheck-<ts>.txt` | 前置检查报告 |
| `reports/deploy-report-<ts>.md` | 部署报告（含访问信息，权限 600） |
| `reports/release-<app>-<ts>.md` | 应用发布报告 |

## 目录结构

```
deploy-k8s/
├── deploy.sh                 主入口
├── config/
│   ├── cluster.yaml          集群配置
│   └── profile/              预置模板
├── lib/
│   ├── common.sh             日志、错误、脱敏
│   ├── yaml.sh               零依赖 YAML 解析
│   ├── config.sh             配置合并与校验
│   ├── options.sh            命令行参数
│   ├── precheck.sh           前置检查
│   ├── remote.sh             远程执行
│   ├── runtime.sh            引擎分发
│   ├── runtime/k3s.sh        K3s 实现
│   ├── install.sh            安装流程
│   ├── join.sh               分段加入
│   ├── ops.sh                运维子命令
│   ├── app.sh                应用发布
│   └── components.sh         可选组件
├── manifests/
│   ├── components/           组件清单
│   └── examples/             示例应用
├── offline/                  离线包
├── scripts/build-offline.sh  离线包构建
├── docs/                     详细文档
└── tests/                    测试
```

## 引擎选择

| 引擎 | 状态 | 说明 |
|---|---|---|
| `k3s`（默认） | 完整验证 | 单二进制，节点 Ready，全部功能可用 |
| `kubeadm` | 控制平面已验证 | 4 个组件 Running；容器环境因无 systemd 节点未 Ready |

```bash
# 使用 kubeadm
./deploy.sh install --engine kubeadm --version v1.31.4
```

kubeadm 需要额外准备（离线包）：

```bash
python3 scripts/pull-k8s-binaries.py --version 1.31.4 --out ./offline/bin
python3 scripts/pull-k8s-images.py --version v1.31.4 --out ./offline/k8s-images
```

## 已知限制

1. **kubeadm 引擎**在容器环境验证到"控制平面 Running"，节点 Ready 需真实 systemd 环境。
2. **系统服务管理**：有 systemd 时用 systemd，否则用 nohup 后台进程（容器/精简系统）。
3. **多节点 SSH 分发**依赖 `ssh`/`scp`，未实现密码认证自动化（需先配置免密）。
4. **kubeadm 引擎**、**HA 多 server** 未完成。

## 更多文档

| 文档 | 内容 |
|---|---|
| **[部署手册](docs/deployment.md)** | **怎么传到服务器、执行哪个文件、完整操作步骤** |
| [参数手册](docs/params.md) | 全部命令行选项 |
| [故障排查](docs/troubleshooting.md) | 常见报错与处理 |
| [验收用例](docs/acceptance.md) | 21 条验收标准执行记录 |
