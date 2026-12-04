#!/usr/bin/env bash
# =============================================================================
# runtime/k3s.sh - K3s 引擎实现
#
# 设计要点：
#   1. 所有操作通过 remote_exec 执行，本地与远程同一套代码
#   2. 每个动作先检查是否已完成（幂等，需求 FR-05.1）
#   3. 离线模式用 airgap 镜像目录，在线模式直接拉取
#   4. 服务管理：systemd 存在时用 systemd，否则用 nohup 后台（容器场景）
# =============================================================================

# -----------------------------------------------------------------------------
# 常量
# -----------------------------------------------------------------------------
K3S_BIN="/usr/local/bin/k3s"
K3S_DATA_DIR="/var/lib/rancher/k3s"
K3S_CONFIG_DIR="/etc/rancher/k3s"
K3S_KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
K3S_SERVICE="k3s"

# 判断目标节点是否有 systemd
_k3s_has_systemd() {
    local node="$1"
    remote_exec_capture "$node" "command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] && echo yes || echo no"
    [ "$RET" = "yes" ]
}

# -----------------------------------------------------------------------------
# 生成 k3s server 参数
# 把 CFG 翻译成 k3s 命令行参数
# -----------------------------------------------------------------------------
_k3s_server_args() {
    local args=""
    args="$args --write-kubeconfig-mode ${CFG[kubeconfig_mode]:-600}"
    args="$args --data-dir ${K3S_DATA_DIR}"
    args="$args --cluster-cidr ${CFG[pod_cidr]}"
    args="$args --service-cidr ${CFG[service_cidr]}"
    args="$args --cluster-dns ${CFG[cluster_dns]}"
    args="$args --https-listen-port ${CFG[api_port]}"

    [ -n "${CFG[node_ip]:-}" ] && args="$args --node-ip ${CFG[node_ip]}"
    [ -n "${CFG[token]:-}" ] && args="$args --token ${CFG[token]}"
    [ -n "${CFG[tls_san]:-}" ] && args="$args --tls-san ${CFG[tls_san]}"
    [ -n "${CFG[mtu]:-}" ] && args="$args --flannel-mtu ${CFG[mtu]}"

    # 网络插件
    case "${CFG[cni]}" in
        calico) args="$args --flannel-backend=none --disable-network-policy=false" ;;
        canal)  args="$args --flannel-backend=vxlan" ;;
        *)      args="$args --flannel-backend=vxlan" ;;
    esac

    # 组件禁用
    local comp
    for comp in $(echo "${CFG[disable_components]}" | tr ',' ' '); do
        case "$comp" in
            ingress|traefik) args="$args --disable traefik" ;;
            loadbalancer|servicelb) args="$args --disable servicelb" ;;
            local-storage) args="$args --disable local-storage" ;;
            metrics-server) args="$args --disable metrics-server" ;;
            coredns) args="$args --disable coredns" ;;
            *)
                # 通用组件名
                args="$args --disable $comp"
                ;;
        esac
    done

    # 仅控制平面
    if [ "${CFG[no_schedule_workload]}" = "1" ]; then
        args="$args --node-taint node-role.kubernetes.io/control-plane=true:NoSchedule"
    fi

    # 审计
    if [ "${CFG[with_audit]}" = "1" ]; then
        args="$args --audit-log-path /var/log/k3s-audit.log"
        args="$args --audit-log-maxage ${CFG[audit_log_days]}"
    fi

    printf '%s' "$args"
}

_k3s_agent_args() {
    local args=""
    args="$args --data-dir ${K3S_DATA_DIR}"
    [ -n "${CFG[node_ip]:-}" ] && args="$args --node-ip ${CFG[node_ip]}"
    [ -n "${CFG[mtu]:-}" ] && args="$args --flannel-mtu ${CFG[mtu]}"
    if [ "${CFG[no_schedule_workload]}" = "1" ]; then
        args="$args --node-taint node-role.kubernetes.io/control-plane=true:NoSchedule"
    fi
    printf '%s' "$args"
}

# -----------------------------------------------------------------------------
# 安装运行时
# -----------------------------------------------------------------------------
rt_k3s_prepare() {
    local node="$1"
    log_info "[${node}] 准备 k3s 运行时"

    # 已安装则跳过
    remote_exec_capture "$node" "test -x ${K3S_BIN} && echo yes"
    if [ "$RET" = "yes" ]; then
        log_info "[${node}] k3s 已安装，跳过"
        return 0
    fi

    if [ "${CFG[offline]}" = "1" ]; then
        # 离线：从离线包复制
        local bin="${CFG[offline_dir]}/k3s"
        [ -f "$bin" ] || die_with_hint "离线包中缺少 k3s 二进制: ${bin}" \
            "执行 scripts/build-offline.sh 构建，或手动放入"

        log_info "[${node}] 安装 k3s 二进制（离线）"
        if [ "$node" = "local" ]; then
            install -m 755 "$bin" "$K3S_BIN"
        else
            remote_copy "$node" "$bin" "/tmp/k3s.$$" || return 1
            remote_exec "$node" "install -m 755 /tmp/k3s.$$ ${K3S_BIN} && rm -f /tmp/k3s.$$" || return 1
        fi

        # 部署 airgap 镜像
        local imgs
        imgs="$(ls "${CFG[offline_dir]}"/k3s-airgap-images-*.tar 2>/dev/null | head -1)"
        if [ -n "$imgs" ]; then
            log_info "[${node}] 导入 airgap 镜像"
            remote_exec "$node" "mkdir -p ${K3S_DATA_DIR}/agent/images" || return 1
            if [ "$node" = "local" ]; then
                cp -f "$imgs" "${K3S_DATA_DIR}/agent/images/"
            else
                remote_copy "$node" "$imgs" "/tmp/k3s-images.$$.tar" || return 1
                remote_exec "$node" "mv /tmp/k3s-images.$$.tar ${K3S_DATA_DIR}/agent/images/" || return 1
            fi
        else
            log_warn "[${node}] 未找到 airgap 镜像包，将依赖本地已有镜像"
        fi
    else
        # 在线：下载安装
        log_info "[${node}] 安装 k3s（在线）"
        remote_exec "$node" "curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION='${CFG[version]}' sh -" || {
            die_with_hint "[${node}] k3s 在线安装失败" \
                "检查外网连通性；或改用离线模式 --offline"
        }
    fi

    # 注册镜像仓库配置
    _k3s_configure_registry "$node"
    return 0
}

# 配置私有仓库与镜像加速
_k3s_configure_registry() {
    local node="$1"
    local mirrors="${CFG[registry_mirror]:-}"
    local insecure="${CFG[insecure_registry]:-}"

    [ -z "$mirrors" ] && [ -z "$insecure" ] && return 0

    log_info "[${node}] 配置镜像仓库"

    local conf=""
    conf+="mirrors:"
    if [ -n "$mirrors" ]; then
        local m
        for m in $(echo "$mirrors" | tr ',' ' '); do
            conf+="\n  docker.io:\n    endpoint:\n      - \"${m}\""
        done
    fi
    conf+="\nconfigs:"
    if [ -n "$insecure" ]; then
        local r
        for r in $(echo "$insecure" | tr ',' ' '); do
            conf+="\n  \"${r}\":\n    auth:\n      username: \"\"\n      password: \"\""
        done
    fi

    remote_exec "$node" "mkdir -p ${K3S_CONFIG_DIR}"
    remote_exec "$node" "printf '%s\n' '${conf}' > ${K3S_CONFIG_DIR}/registries.yaml"
}

# -----------------------------------------------------------------------------
# Server 初始化
# -----------------------------------------------------------------------------
rt_k3s_server_init() {
    local node="$1"
    log_info "[${node}] 初始化控制平面"

    # 幂等：已初始化则跳过
    remote_exec_capture "$node" "test -f ${K3S_CONFIG_DIR}/k3s.yaml && echo yes"
    if [ "$RET" = "yes" ]; then
        log_info "[${node}] 控制平面已初始化，跳过"
        return 0
    fi

    local args
    args="$(_k3s_server_args)"

    if _k3s_has_systemd "$node"; then
        # systemd 方式
        log_info "[${node}] 通过 systemd 启动 k3s"
        local unit="[Unit]
Description=Lightweight Kubernetes
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
ExecStart=${K3S_BIN} server ${args}
KillMode=process
Delegate=yes
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
TimeoutStartSec=0
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target"
        remote_exec "$node" "printf '%s\n' '${unit}' > /etc/systemd/system/k3s.service" || return 1
        remote_exec "$node" "systemctl daemon-reload && systemctl enable k3s && systemctl restart k3s" || return 1
    else
        # 无 systemd：后台运行（容器/最小化系统）
        log_info "[${node}] 无 systemd，后台启动 k3s"
        remote_exec "$node" "mkdir -p ${K3S_DATA_DIR}" || return 1
        remote_exec "$node" "nohup ${K3S_BIN} server ${args} > /var/log/k3s.log 2>&1 & echo \$! > /var/run/k3s.pid" || return 1
    fi

    # 等待 kubeconfig 生成
    local waited=0
    while [ $waited -lt 120 ]; do
        remote_exec_capture "$node" "test -f ${K3S_KUBECONFIG} && echo yes"
        [ "$RET" = "yes" ] && break
        sleep 2
        waited=$((waited + 2))
        [ $((waited % 20)) -eq 0 ] && log_debug "[${node}] 等待 kubeconfig... ${waited}s" || true
    done

    if [ "$RET" != "yes" ] && [ "$DK_DRY_RUN" != "1" ]; then
        log_error "[${node}] k3s server 启动超时"
        remote_exec "$node" "tail -30 /var/log/k3s.log 2>/dev/null || journalctl -u k3s --no-pager -n 30 2>/dev/null" 2>&1 | while read -r l; do log_debug "  │ $l"; done
        return 1
    fi

    log_ok "[${node}] 控制平面就绪"
    return 0
}

# -----------------------------------------------------------------------------
# 加入集群
# -----------------------------------------------------------------------------
rt_k3s_agent_join() {
    local node="$1" server_url="$2" token="$3"
    log_info "[${node}] 加入集群 ${server_url}"

    # 幂等检查
    remote_exec_capture "$node" "test -f ${K3S_CONFIG_DIR}/k3s-agent.yaml && echo yes"
    if [ "$RET" = "yes" ]; then
        log_info "[${node}] 已加入集群，跳过"
        return 0
    fi

    local args
    args="$(_k3s_agent_args)"

    if _k3s_has_systemd "$node"; then
        local unit="[Unit]
Description=Lightweight Kubernetes Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
Environment=K3S_URL=${server_url}
Environment=K3S_TOKEN=${token}
ExecStart=${K3S_BIN} agent ${args}
KillMode=process
Delegate=yes
LimitNOFILE=1048576
TasksMax=infinity
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target"
        remote_exec "$node" "printf '%s\n' '${unit}' > /etc/systemd/system/k3s-agent.service" || return 1
        remote_exec "$node" "systemctl daemon-reload && systemctl enable k3s-agent && systemctl restart k3s-agent" || return 1
    else
        remote_exec "$node" "mkdir -p ${K3S_DATA_DIR}" || return 1
        remote_exec "$node" "K3S_URL='${server_url}' K3S_TOKEN='${token}' nohup ${K3S_BIN} agent ${args} > /var/log/k3s-agent.log 2>&1 & echo \$! > /var/run/k3s-agent.pid" || return 1
    fi

    log_ok "[${node}] 加入请求已提交"
    return 0
}

# server 加入（HA 场景）
rt_k3s_server_join() {
    local node="$1" server_url="$2" token="$3"
    log_info "[${node}] 作为控制平面加入 ${server_url}"
    local args
    args="$(_k3s_server_args)"
    args="$args --server ${server_url} --token ${token}"

    if _k3s_has_systemd "$node"; then
        remote_exec "$node" "systemctl stop k3s 2>/dev/null; K3S_URL='${server_url}' K3S_TOKEN='${token}' nohup ${K3S_BIN} server ${args} > /var/log/k3s.log 2>&1 &" || return 1
    else
        remote_exec "$node" "nohup ${K3S_BIN} server ${args} > /var/log/k3s.log 2>&1 &" || return 1
    fi
    return 0
}

# -----------------------------------------------------------------------------
# 状态查询
# -----------------------------------------------------------------------------
rt_k3s_is_installed() {
    local node="$1"
    remote_exec_capture "$node" "test -f ${K3S_KUBECONFIG} && echo yes"
    [ "$RET" = "yes" ]
}

rt_k3s_kubeconfig() {
    local node="$1"
    printf '%s' "$K3S_KUBECONFIG"
}

rt_k3s_get_token() {
    local node="$1"
    remote_exec_capture "$node" "cat ${K3S_DATA_DIR}/server/token 2>/dev/null"
    printf '%s' "$RET"
}

rt_k3s_get_agent_token() {
    local node="$1"
    remote_exec_capture "$node" "cat ${K3S_DATA_DIR}/server/agent-token 2>/dev/null"
    local t="$RET"
    # 旧版本没有 agent-token，用 node token
    if [ -z "$t" ]; then
        t="$(rt_k3s_get_token "$node")"
    fi
    printf '%s' "$t"
}

# rt_k3s_kubectl <node> <args...>
rt_k3s_kubectl() {
    local node="$1"; shift
    local args="$*"
    remote_exec "$node" "${K3S_BIN} kubectl --kubeconfig ${K3S_KUBECONFIG} ${args}"
}

# 等待节点 Ready
rt_k3s_wait_ready() {
    local node="$1" timeout="${2:-300}"
    local elapsed=0
    log_info "[${node}] 等待节点 Ready（超时 ${timeout}s）"

    while [ $elapsed -lt "$timeout" ]; do
        remote_exec_capture "$node" "${K3S_BIN} kubectl --kubeconfig ${K3S_KUBECONFIG} get nodes --no-headers 2>/dev/null | awk '{print \$2}' | grep -c Ready"
        if [ "${RET:-0}" -gt 0 ]; then
            log_ok "[${node}] 节点已 Ready（${elapsed}s）"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
        [ $((elapsed % 30)) -eq 0 ] && log_debug "[${node}] 等待中... ${elapsed}s" || true
    done
    log_error "[${node}] 等待 Ready 超时（${timeout}s）"
    return 1
}

# -----------------------------------------------------------------------------
# 服务控制
# -----------------------------------------------------------------------------
rt_k3s_service_stop() {
    local node="$1"
    if _k3s_has_systemd "$node"; then
        remote_exec "$node" "systemctl stop k3s k3s-agent 2>/dev/null; systemctl disable k3s k3s-agent 2>/dev/null; true"
    else
        remote_exec "$node" "kill \$(cat /var/run/k3s.pid 2>/dev/null) 2>/dev/null; kill \$(cat /var/run/k3s-agent.pid 2>/dev/null) 2>/dev/null; pkill -f 'k3s (server|agent)' 2>/dev/null; true"
    fi
}

rt_k3s_service_start() {
    local node="$1"
    if _k3s_has_systemd "$node"; then
        remote_exec "$node" "systemctl start k3s 2>/dev/null || systemctl start k3s-agent 2>/dev/null"
    fi
}

# -----------------------------------------------------------------------------
# 卸载
# -----------------------------------------------------------------------------
rt_k3s_uninstall() {
    local node="$1" keep_data="${2:-0}"
    log_info "[${node}] 卸载 k3s"

    if remote_exec_capture "$node" "test -x /usr/local/bin/k3s-uninstall.sh && echo yes"; [ "$RET" = "yes" ]; then
        remote_exec "$node" "/usr/local/bin/k3s-uninstall.sh" || true
    fi

    rt_k3s_service_stop "$node"

    if [ "$keep_data" != "1" ]; then
        remote_exec "$node" "rm -rf ${K3S_DATA_DIR} ${K3S_CONFIG_DIR}" || true
    fi
    remote_exec "$node" "rm -f ${K3S_BIN} /etc/systemd/system/k3s.service /etc/systemd/system/k3s-agent.service" || true
    remote_exec "$node" "systemctl daemon-reload 2>/dev/null; true" || true

    log_ok "[${node}] 卸载完成"
    return 0
}

# -----------------------------------------------------------------------------
# 备份
# -----------------------------------------------------------------------------
rt_k3s_backup() {
    local node="$1" out="$2"
    log_info "[${node}] 备份集群数据"
    # k3s 内置快照
    remote_exec "$node" "${K3S_BIN} etcd-snapshot save --name backup-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || {
        # 非 etcd 后端（sqlite）：直接打包数据目录
        remote_exec "$node" "tar -czf '${out}' -C ${K3S_DATA_DIR} server 2>/dev/null"
    }
    return 0
}
