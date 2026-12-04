# 部署手册

本文档说明**如何把脚本放到服务器上并执行**。从零开始，按顺序做即可。

---

## 一、先看清楚要传什么

整个 `deploy-k8s/` 目录约 **958 MB**，其中 99% 是离线安装包：

```
deploy-k8s/
├── deploy.sh              ← 唯一入口，所有操作都从这里开始
├── lib/                   脚本内部实现（不用管）
├── config/                配置文件
├── manifests/             应用清单模板与组件 YAML
├── scripts/               离线包构建工具
├── offline/               ★ 957 MB，离线安装包（必须一起传）
├── docs/                  文档
└── tests/                 测试脚本（交付时可不传）
```

**结论：整个目录一起传。** 不要只传 `deploy.sh`，它依赖 `lib/` 和 `offline/`。

---

## 二、传输到服务器

### 方式 A：scp（推荐）

在**你本地电脑**的终端执行：

```bash
# 传输整个目录（约 958 MB，视网络 5~20 分钟）
scp -r deploy-k8s root@192.168.1.10:/opt/

# 如果服务器不是 22 端口
scp -r -P 2222 deploy-k8s root@192.168.1.10:/opt/
```

### 方式 B：先打包再传（网络慢时更稳，可断点续传）

```bash
# 本地打包
tar -czf deploy-k8s.tar.gz deploy-k8s/

# 传输（-C 支持断点续传，中断后重跑即可）
rsync -avP deploy-k8s.tar.gz root@192.168.1.10:/opt/

# 服务器上解压
ssh root@192.168.1.10
cd /opt && tar -xzf deploy-k8s.tar.gz
```

### 方式 C：U 盘 / 移动介质

客户内网完全隔离时：

```bash
# 拷贝后校验完整性
sha256sum -c deploy-k8s/offline/MANIFEST
```

> **传输后用 `ls -la /opt/deploy-k8s/offline/` 确认文件大小正常**，
> 传输中断会导致离线包损坏，部署时报"镜像缺失"。

---

## 三、登录服务器并检查环境

```bash
ssh root@192.168.1.10
cd /opt/deploy-k8s
```

### 3.1 确认有执行权限

```bash
chmod +x deploy.sh
```

> 从 Windows 拷过来的文件可能没有执行权限，或带 CRLF 换行符。
> 如果执行时报 `bash: ./deploy.sh: /bin/bash^M: bad interpreter`，
> 执行 `sed -i 's/\r$//' deploy.sh lib/*.sh lib/runtime/*.sh` 修复。

### 3.2 运行环境检查（不安装任何东西）

```bash
./deploy.sh precheck
```

输出示例：

```
  环境检查
  ✓ 操作系统           ubuntu 22.04
  ✓ 系统架构           x86_64
  ✓ 内核版本           5.15.0-91-generic
  ✓ CPU 核数           8 核
  ✓ 内存               15872 MB
  ✓ 根分区空间         48G 可用（/var/lib）
  ! Swap              已开启（4194304KB）
  ✓ 内核模块           overlay / br_netfilter 已加载
  ...
  ✓ 离线包             ./offline（957M）
  检查完成：19 项，警告 2，失败 0
```

- **全部 `✓` 或 `!`** → 可以继续
- **出现 `✗`** → 会打印修复建议，修完再跑

> `!` 警告项（swap 未关、时间未同步等）脚本会自动处理，不用管。

---

## 四、开始部署

### 场景 1：单节点（开发测试 / 小规模）

```bash
./deploy.sh install --mode single
```

约 10 秒完成（离线包已在本地）。完成后输出：

```
========== 部署完成（10s）==========
集群名称: k8s-cluster
集群版本: k3s v1.37.3+k3s1
接入地址: https://192.168.1.10:6443
kubeconfig: /etc/rancher/k3s/k3s.yaml
配置指纹: 95f914ceeacca4ea
```

### 场景 2：多节点（1 台主控 + N 台工作节点）

**第一步：配置 SSH 免密**（在**主控机**上执行）

```bash
# 生成密钥（已有则跳过）
ssh-keygen -t rsa -N '' -f ~/.ssh/id_rsa

# 分发到所有节点（包括自己）
for ip in 192.168.1.10 192.168.1.11 192.168.1.12; do
    ssh-copy-id root@$ip
done

# 验证：应该无需密码直接返回
ssh root@192.168.1.11 "hostname"
```

**第二步：修改节点清单**

编辑 `config/cluster.yaml`：

```yaml
cluster:
  name: prod-cluster
  mode: multi

nodes:
  - ip: 192.168.1.10
    role: server
  - ip: 192.168.1.11
    role: agent
  - ip: 192.168.1.12
    role: agent
```

**第三步：把脚本分发到所有节点**

```bash
for ip in 192.168.1.11 192.168.1.12; do
    scp -r /opt/deploy-k8s root@$ip:/opt/
done
```

**第四步：一条命令部署**

```bash
./deploy.sh install -c config/cluster.yaml
```

输出节点汇总表：

```
========== 节点汇总 ==========
节点              角色    结果   说明
192.168.1.10      server  成功
192.168.1.11      agent   成功
192.168.1.12      agent   成功
```

### 场景 3：分段部署（跨网段 / 节点间 SSH 不通）

**在 server 节点执行：**

```bash
./deploy.sh install --mode single --role server
```

完成后会输出加入命令（token 在报告里）：

```
节点加入命令（在 agent 节点执行）：
  ./deploy.sh join --server https://192.168.1.10:6443 --token <见报告文件>
```

查看完整 token：

```bash
grep -A3 "加入令牌" reports/deploy-report-*.md
```

**在每台 agent 节点执行**（先确保脚本已拷过去）：

```bash
cd /opt/deploy-k8s
./deploy.sh join --server https://192.168.1.10:6443 --token K10xxxxx...
```

---

## 五、验证部署结果

### 5.1 查看集群状态

```bash
./deploy.sh status
```

```
集群状态

集群版本: v1.37.3+k3s1

节点
  NAME       STATUS   ROLES           AGE   VERSION
  10e9ac7a   Ready    control-plane   38s   v1.37.3+k3s1

控制平面组件
✓ API Server 健康
```

### 5.2 用 kubectl 直接看

```bash
k3s kubectl get nodes
k3s kubectl get pods -A
```

### 5.3 健康诊断

```bash
./deploy.sh doctor
```

检查 6 项：节点状态、系统组件、证书有效期、磁盘水位、时间同步、网络。

### 5.4 在本地电脑上使用 kubectl

```bash
# 在服务器上导出 kubeconfig
./deploy.sh kubeconfig --kubeconfig-out /tmp/kubeconfig

# 下载到本地
# （在你的本地电脑执行）
scp root@192.168.1.10:/tmp/kubeconfig ~/.kube/config

# 本地验证
kubectl get nodes
```

---

## 六、日常使用

### 应用发布

```bash
# 首次部署
./deploy.sh app deploy --manifest ./manifests/examples/demo-app.yaml -n demo

# 滚动更新镜像
./deploy.sh app deploy --manifest ./manifests/examples/demo-app.yaml -n demo \
  --image myapp --tag v1.2.3

# 查看发布历史
./deploy.sh app history -n demo

# 回滚
./deploy.sh app rollback -n demo
```

### 扩容

```bash
# 追加节点（改好 cluster.yaml 后）
./deploy.sh scale --add -c config/cluster.yaml
```

### 下线节点

```bash
./deploy.sh scale --remove --node-ip 192.168.1.12
```

### 卸载

```bash
# 会要求输入 YES 确认
./deploy.sh uninstall

# 保留数据
./deploy.sh uninstall --keep-data
```

---

## 七、产物位置

每次执行都会在脚本目录下生成：

| 文件 | 说明 |
|---|---|
| `logs/deploy-<时间>.log` | 完整运行日志（token 已打码） |
| `reports/deploy-report-<时间>.md` | 部署报告，**含完整 token，权限 600** |
| `reports/precheck-<时间>.txt` | 环境检查报告 |
| `reports/effective-config.yaml` | 本次实际生效的配置 |
| `reports/release-<app>-<时间>.md` | 应用发布报告 |

---

## 八、常见问题

### Q1: 一定要用 root 吗？

是。K3s 需要写 `/etc`、`/var/lib`、加载内核模块。非 root 会直接失败。

### Q2: 服务器上没有外网，能装吗？

**能，这就是设计目标。** `offline/` 里已包含所有二进制和镜像，全程不联网。

### Q3: 报错 `bad interpreter: /bin/bash^M`

文件从 Windows 拷过来带了 CRLF 换行：

```bash
sed -i 's/\r$//' deploy.sh lib/*.sh lib/runtime/*.sh scripts/*.sh
```

### Q4: 报错 `离线包 缺少: ...`

传输不完整。检查：

```bash
ls -la offline/
# 应该看到：k3s (78M)、k3s-airgap-images-amd64.tar (178M)、bin/、k8s-images/
sha256sum -c offline/MANIFEST 2>/dev/null | grep -v OK
```

### Q5: 重复执行 install 会怎样？

安全的。检测到集群已存在会直接提示并退出（返回码 0），不做任何变更。

### Q6: 多节点部署时某个节点失败怎么办？

其他节点继续，最后输出汇总表。修好失败的节点后：

```bash
./deploy.sh install -c config/cluster.yaml --resume
```

只会处理失败节点，已成功的跳过。

### Q7: 怎么用 kubeadm 而不是 k3s？

```bash
./deploy.sh install --mode single --engine kubeadm
```

> 注意：kubeadm 引擎的节点 Ready 需要 systemd 环境（真实服务器），
> 且离线包需包含 `offline/bin/` 和 `offline/k8s-images/`（已包含）。

---

## 九、最简检查清单

部署前逐项确认：

- [ ] 整个 `deploy-k8s/` 目录已传到服务器 `/opt/deploy-k8s`
- [ ] `offline/` 目录大小约 957 MB
- [ ] 以 root 身份登录
- [ ] `./deploy.sh precheck` 无 `✗` 项
- [ ] 多节点模式：已配置 SSH 免密，`config/cluster.yaml` 节点清单正确

然后执行：

```bash
cd /opt/deploy-k8s
./deploy.sh precheck
./deploy.sh install --mode single
./deploy.sh status
```

---

## 附：完整命令速查

| 命令 | 作用 |
|---|---|
| `./deploy.sh precheck` | 环境检查 |
| `./deploy.sh install --mode single` | 单节点部署 |
| `./deploy.sh install -c config/cluster.yaml` | 多节点部署 |
| `./deploy.sh join --server <url> --token <token>` | 分段模式加入 |
| `./deploy.sh status` | 集群状态 |
| `./deploy.sh doctor` | 健康诊断 |
| `./deploy.sh scale --add -c <file>` | 追加节点 |
| `./deploy.sh scale --remove --node-ip <ip>` | 下线节点 |
| `./deploy.sh app deploy --manifest <path> -n <ns>` | 应用发布 |
| `./deploy.sh app rollback -n <ns>` | 应用回滚 |
| `./deploy.sh backup` | 备份 |
| `./deploy.sh kubeconfig` | 导出 kubeconfig |
| `./deploy.sh logs` | 导出日志包 |
| `./deploy.sh uninstall` | 卸载 |
| `./deploy.sh help` | 查看帮助 |
| `./deploy.sh help --all` | 查看全部参数 |
