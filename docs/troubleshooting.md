# 故障排查

## 部署前

### 前置检查失败怎么办

```bash
./deploy.sh precheck
```

每项失败都会给出修复建议。常见项：

| 检查项 | 失败原因 | 修复 |
|---|---|---|
| 内存不足 | < 2G | 扩容或加 swap（K8s 不支持 swap，建议扩容） |
| 根分区不足 | < 20G | 清理或扩容 |
| API 端口被占用 | 6443 被占用 | `ss -lntp \| grep 6443` 定位，或 `--api-port` 换端口 |
| 非 root | 权限不足 | 用 root 或配置 sudo 免密 |
| 已有集群 | 检测到 k3s | 先 `uninstall` 或 `--force` |

可自动修复的项：

```bash
./deploy.sh precheck    # 失败后按提示确认自动修复
# 或
./deploy.sh precheck --fix   # 只修不装
```

### 离线包缺失

```
✗ 离线包  缺少: k3s 二进制
```

在能联网的机器上构建：

```bash
./scripts/build-offline.sh --arch amd64
```

然后复制整个 `offline/` 目录到目标机器。

---

## 部署中

### k3s server 启动超时

```bash
# 查看日志
journalctl -u k3s -n 100 --no-pager
# 或（无 systemd）
tail -100 /var/log/k3s.log
```

常见原因：

| 现象 | 原因 | 修复 |
|---|---|---|
| `overlayfs snapshotter cannot be enabled` | 文件系统不支持 overlay | 数据目录换到 ext4/xfs 分区 |
| `failed to pull image` | 镜像拉不到 | 检查离线包或镜像仓库 |
| `port 6443 already in use` | 端口占用 | 停掉占用进程或换端口 |

### agent 加入失败

```bash
./deploy.sh join --server https://IP:6443 --token XXX
```

脚本会依次检查：

1. **连通性** — 不通时给出安全组/防火墙排查建议
2. **版本一致性** — 不一致时拒绝（`--force` 可强制）
3. **幂等** — 已在集群中直接返回

手动排查：

```bash
# 在 agent 节点
telnet <server-ip> 6443
# 或
curl -k https://<server-ip>:6443/healthz

# 在 server 节点确认 API 在监听
ss -lntp | grep 6443
```

### 节点一直 NotReady

```bash
# 在 server 节点
kubectl describe node <节点名>

# 在问题节点
journalctl -u k3s-agent -n 100 --no-pager
```

常见原因：

- **CNI 未就绪** — `kubectl get pods -n kube-system | grep -E "flannel|calico"`
- **kubelet 证书问题** — 检查节点时间是否同步
- **磁盘压力** — `df -h` 看是否满了

---

## 部署后

### doctor 诊断

```bash
./deploy.sh doctor
```

检查 6 项：节点状态、系统组件、证书、磁盘、时间同步、网络。

### 应用发布失败

发布失败会自动回滚，并输出诊断：

```bash
./deploy.sh app deploy --manifest app.yaml -n prod
```

如果看到 `ErrImagePull`：

```bash
# 检查镜像地址
kubectl get deploy <name> -n prod -o jsonpath='{.spec.template.spec.containers[0].image}'

# 私有仓库需要 imagePullSecrets
kubectl create secret docker-registry regcred \
  --docker-server=<registry> \
  --docker-username=<user> \
  --docker-password=<pass> \
  -n prod
```

### 手动回滚

```bash
# 查看历史
./deploy.sh app history -n prod

# 回滚到上一个版本
./deploy.sh app rollback -n prod

# 回滚到指定版本
./deploy.sh app rollback -n prod --to 2
```

### 收集日志

```bash
./deploy.sh logs
# 输出 reports/logs-<ts>.tar.gz
```

包含：运行日志、k3s 日志、节点与 Pod 状态、事件、系统信息。

---

## 卸载

```bash
# 卸载整个集群（需输入 YES）
./deploy.sh uninstall

# 保留数据
./deploy.sh uninstall --keep-data

# 非交互（CI）
DK_CONFIRM_WORD=YES ./deploy.sh uninstall

# 只移除某个节点（在 server 上执行）
./deploy.sh scale --remove --node-ip 10.0.0.5
```

卸载后脚本会校验残留：

```
✓ 无残留进程、目录或二进制
```

如有残留，手动清理：

```bash
# 网卡
ip link delete cni0
ip link delete flannel.1

# 目录
rm -rf /var/lib/rancher /etc/rancher
rm -f /usr/local/bin/k3s
```

---

## 常见问题

**Q: 脚本能在 CentOS 7 上跑吗？**

理论支持（内核 3.10+），但未实测。CentOS 7 的 bash 4.2 可能有个别语法兼容问题，建议用 4.4+。

**Q: 支持 ARM64 吗？**

支持。离线包用 `--arch arm64` 构建即可。脚本已做架构检查。

**Q: 多节点模式必须先配置 SSH 免密吗？**

是。当前版本未实现密码认证自动化。配置：

```bash
ssh-keygen -t rsa -N '' -f ~/.ssh/id_rsa
ssh-copy-id root@<节点IP>
```

**Q: 为什么 `--yes` 不能跳过卸载确认？**

这是有意的设计。危险操作（卸载、下线节点、恢复快照）必须显式确认，防止误操作。自动化场景用 `DK_CONFIRM_WORD=YES`。

**Q: 日志里的 token 为什么是打码的？**

安全要求（需求 7.3）。完整 token 在部署报告的「访问信息」章节，报告文件权限为 600。
