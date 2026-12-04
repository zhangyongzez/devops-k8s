# runtime 抽象层说明

本目录放各引擎的具体实现。`lib/runtime.sh` 是统一入口。

## 接口契约

每个引擎实现以下函数，签名固定：

| 函数 | 说明 | 返回 |
|---|---|---|
| `rt_name` | 引擎名 | stdout |
| `rt_prepare <node>` | 安装运行时（k3s 二进制 / kubelet 等） | 0 |
| `rt_server_init <node>` | 初始化控制平面 | 0 |
| `rt_server_join <node> <server_url> <token>` | 作为 server 加入（HA） | 0 |
| `rt_agent_join <node> <server_url> <token>` | 作为 agent 加入 | 0 |
| `rt_is_installed <node>` | 是否已安装 | 0/1 |
| `rt_uninstall <node>` | 卸载本节点 | 0 |
| `rt_kubeconfig <node>` | 输出 kubeconfig 路径 | stdout |
| `rt_get_token <node>` | 读取 node token | stdout |
| `rt_get_agent_token <node>` | 读取 agent token | stdout |
| `rt_kubectl <args...>` | 执行 kubectl | 0 |
| `rt_wait_ready <node> <timeout>` | 等待节点 Ready | 0 |
| `rt_service_start <node>` / `rt_service_stop <node>` | 服务管理 | 0 |
| `rt_backup <node> <path>` | 数据备份 | 0 |

## 关键约定

- 所有函数在 `DK_CURRENT_NODE` 上下文中执行
- 单节点模式：`node` 参数为 `local`
- 远程模式：`node` 参数为 IP，通过 `remote_exec` 分发
- 所有函数必须幂等：已完成的动作再次执行返回 0
