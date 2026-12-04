# 参数手册

所有选项同时支持命令行与配置文件，命令行优先。

## 基础与角色

| 选项 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `--mode` | single / multi | single | 部署模式 |
| `--execute` | oneshot / segment | oneshot | 一键 / 分段 |
| `--engine` | k3s / kubeadm | k3s | 部署引擎 |
| `--role` | server / agent | server | 节点角色 |
| `--cluster-name` | 字符串 | k8s-cluster | 集群名称 |
| `--version` | 版本号 | v1.37.3+k3s1 | 集群版本 |
| `--node-ip` | IP | 自动探测 | 集群通信 IP |
| `--api-port` | 端口 | 6443 | API 端口 |
| `--data-dir` | 路径 | /var/lib/k8s | 数据目录 |
| `--config`, `-c` | 文件 | 无 | 配置文件 |
| `--profile` | 模板名 | 无 | 预置模板 |

## 网络

| 选项 | 默认 | 说明 |
|---|---|---|
| `--pod-cidr` | 10.42.0.0/16 | Pod 网段 |
| `--service-cidr` | 10.43.0.0/16 | Service 网段 |
| `--cluster-dns` | 10.43.0.10 | 集群 DNS |
| `--cni` | flannel | flannel / calico / canal |
| `--mtu` | 自动 | 跨 VPN 时下调 |
| `--http-proxy` | 无 | HTTP 代理 |
| `--https-proxy` | 无 | HTTPS 代理 |
| `--no-proxy` | 无 | 不走代理 |
| `--registry-mirror` | 无 | 镜像加速 |
| `--insecure-registry` | 无 | 私有仓库 |
| `--registry-auth` | 无 | 仓库凭据 |

## 组件

| 选项 | 说明 |
|---|---|
| `--disable` | 禁用组件，逗号分隔 |
| `--enable` | 额外组件 |
| `--storage-class` | 默认存储类型 |
| `--ingress` / `--no-ingress` | 入口控制器 |
| `--with-metrics` | 指标采集 |
| `--with-dashboard` | 监控看板 |
| `--with-logs` | 日志采集 |
| `--with-audit` | 审计日志 |
| `--audit-log-days` | 审计保留天数（默认 30） |

## 安全

| 选项 | 说明 |
|---|---|
| `--token` | 加入令牌（不指定自动生成） |
| `--tls-san` | 额外证书 SAN |
| `--kubeconfig-mode` | 权限（默认 600） |
| `--kubeconfig-out` | 输出路径 |
| `--disable-firewall-check` | 跳过防火墙检查 |
| `--cert-rotate` | 证书轮换提醒周期 |

## 离线

| 选项 | 说明 |
|---|---|
| `--offline` | 离线模式（默认） |
| `--no-offline` | 在线模式 |
| `--offline-dir` | 离线包目录 |
| `--offline-verify` | 校验离线包 |
| `--skip-image-pull-check` | 跳过镜像预检 |

## 执行控制

| 选项 | 说明 |
|---|---|
| `--dry-run` | 只打印不执行 |
| `--yes`, `-y` | 跳过普通确认 |
| `--force` | 强制覆盖 |
| `--resume` | 从失败处继续 |
| `--timeout` | 单步超时（秒，默认 600） |
| `--parallel` | 并发节点数（默认 1） |
| `--ssh-user` / `--ssh-port` / `--ssh-key` / `--ssh-password` | SSH 认证 |
| `--skip-precheck` | 跳过前置检查 |
| `--log-level` | error/warn/info/debug |
| `--report-dir` | 报告目录 |
| `--no-auto-rollback` | 失败不自动回滚 |
| `--orchestrator-only` | 主控机仅编排 |
| `--no-schedule-workload` | 仅控制平面 |

## 分段模式

| 选项 | 说明 |
|---|---|
| `--server` | server 地址（join 用） |
| `--token` | 加入令牌（join 用） |

## 扩缩容

| 选项 | 说明 |
|---|---|
| `--add` | 追加节点 |
| `--remove` | 下线节点 |
| `--drain-only` | 只驱逐不删除 |
| `--node-ip` | 目标节点 |
| `--keep-data` | 卸载保留数据 |

## 应用发布

| 选项 | 说明 |
|---|---|
| `--manifest` | 清单文件或目录 |
| `--namespace`, `-n` | 命名空间 |
| `--image` | 镜像地址 |
| `--tag` | 镜像标签 |
| `--replicas` | 副本数 |
| `--strategy` | 发布策略 |
| `--max-surge` | 最大超出副本 |
| `--max-unavailable` | 最大不可用副本 |
| `--wait-timeout` | 等待超时（秒） |
| `--auto-rollback` | 失败自动回滚 |
| `--to` | 回滚目标版本 |
| `--app` | 应用名（pause/resume） |

## 环境变量

任何配置项都可用 `DK_<大写名>` 覆盖：

```bash
DK_MODE=multi DK_POD_CIDR=10.244.0.0/16 ./deploy.sh install
```

## 危险操作确认

非交互场景（CI/自动化）执行卸载等危险操作，需显式设置确认词：

```bash
DK_CONFIRM_WORD=YES ./deploy.sh uninstall
```

`--yes` **不会**跳过危险操作确认。
