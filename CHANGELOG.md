## v1.0.0 (2026-12-03)

首个可用版本。

### 功能

- **部署**：单节点 / 多节点（SSH 分发）/ 分段执行
- **引擎**：K3s（v1.37.2+k3s1 已验证）
- **前置检查**：19 项，分 PASS/WARN/FAIL，每项带修复建议，支持 `--fix`
- **配置体系**：5 层优先级（命令行 > 环境变量 > 配置文件 > 模板 > 默认值），零依赖 YAML 解析
- **幂等**：重复 install / join 安全跳过
- **应用发布**：滚动更新、失败自动回滚、历史查询、灰度暂停
- **可选组件**：metrics-server / Prometheus / Grafana / Loki / Promtail（静态清单）
- **运维**：status / doctor / backup / restore / kubeconfig / logs / scale / uninstall
- **离线包**：`scripts/build-offline.sh`，多源回退、完整性校验

### 已知限制

- `--engine kubeadm` 未实现（接口已预留）
- 多节点 SSH 分发需预配免密
- 多 server HA 未实现
- 仅在 Ubuntu 24.04 + K3s 上验证

### 修复的缺陷（开发过程中发现）

- 关联数组未声明导致 `CFG[x]=value` 被当作算术求值
- `DK_VERSION` 与配置项 `version` 环境变量冲突
- YAML 布尔值 `true` 与内部 `1` 不一致
- 子命令缺失 `rt_load_engine` 导致静默退出
- `&&` 链作为函数末行导致非零返回
- CRLF 行尾在 Linux 上破坏语法
- 回滚未真正等待完成即报成功
- 发布失败退出码为 0

## 补充（2026-12-04）

### 新增 kubeadm 引擎

- `lib/runtime/kubeadm.sh`：完整实现（init / join / uninstall / backup）
- `scripts/pull-k8s-binaries.py`：从阿里云镜像下载 kubeadm/kubelet/kubectl（纯 Python 解 deb）
- `scripts/pull-k8s-images.py`：通过 registry API 下载 k8s 系统镜像（绕过 Docker 代理限制）
- `tests/lab-kubeadm.sh`：Docker 容器内验证 kubeadm 全链路

**验证结果**：4 个控制平面组件（etcd/apiserver/controller-manager/scheduler）全部 Running，
节点注册成功。节点 Ready 需真实 systemd 环境。

### 新增测试工具

- `tests/ssh-shim.sh`：把 ssh/scp 翻译成 docker exec/cp，验证多节点远程执行
- `tests/lab-oneshot.sh`：4 节点一键部署验证

### 已补充验证的验收项

| 编号 | 场景 | 结果 |
|---|---|---|
| AC-04 | 一键模式 1 台节点失败 | ✅ 失败隔离正确，汇总表准确 |
| AC-05 | `--resume` 只重试失败节点 | ✅ 跳过 3 个已完成节点，新节点成功 |
| AC-20 | `scale --remove` 下线节点 | ✅ 驱逐 → 移除，节点消失 |
