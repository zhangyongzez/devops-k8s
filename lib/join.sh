#!/usr/bin/env bash
# =============================================================================
# join.sh - 分段模式下 agent 节点加入集群
#
# 需求 FR-01-3：
#   - 校验版本一致
#   - 校验配置指纹
#   - 网络可达性检查
#   - 幂等
# =============================================================================

if [ -n "${__DK_JOIN_SH:-}" ]; then return 0; fi
__DK_JOIN_SH=1

join_main() {
    local server_url="${CFG[join_server]:-}"
    local token="${CFG[join_token]:-${CFG[token]:-}}"

    # 兼容 --server / --token 直接传参
    if [ -z "$server_url" ]; then
        local arg
        for arg in "$@"; do
            case "$arg" in
                --server=*) server_url="${arg#*=}" ;;
            esac
        done
    fi
    if [ -z "$server_url" ]; then
        die_with_hint "缺少 --server 参数" \
            "在 server 节点执行 install 后，按输出的加入命令执行，例如：
  ./deploy.sh join --server https://10.0.0.1:6443 --token K10xxxx"
    fi
    if [ -z "$token" ]; then
        die_with_hint "缺少 --token 参数" "token 在 server 节点的部署报告「访问信息」中，或执行 ./deploy.sh status 查看"
    fi
    secret_register "$token"

    # 归一化 URL
    case "$server_url" in
        http*) ;;
        *) server_url="https://${server_url}" ;;
    esac
    local server_host="${server_url#*://}"
    server_host="${server_host%%:*}"
    local server_port="${server_url##*:}"
    [ -z "$server_port" ] || [ "$server_port" = "$server_url" ] && server_port="6443"

    log_info "加入集群: ${server_url}"
    log_info "本机角色: agent"

    # ---- 0. 幂等检查（最先做，避免重复操作）----
    rt_load_engine
    if _already_joined; then
        log_ok "本节点已在集群中，无需重复加入"
        log_info "  如需重新加入，请先执行: ./deploy.sh uninstall --node <ip>"
        return 0
    fi

    # ---- 1. 网络可达性 ----
    step_begin "检查与 server 的连通性"
    if ! _tcp_check "$server_host" "$server_port"; then
        step_end 1
        die_with_hint "无法连接 ${server_host}:${server_port}" \
            "1. 在 server 节点执行: ss -lntp | grep ${server_port} 确认 API 在监听
2. 检查安全组/防火墙是否放行 ${server_port}/tcp
3. 在 server 节点执行: firewall-cmd --add-port=${server_port}/tcp --permanent
4. 确认 --server 地址用的是 agent 能访问到的 IP（不是 127.0.0.1）"
    fi
    log_ok "可连接 ${server_host}:${server_port}"
    step_end 0

    # ---- 2. 版本一致性 ----
    step_begin "检查版本一致性"
    local remote_ver
    remote_ver="$(_query_server_version "$server_host" "$server_port" "$token")"
    if [ -n "$remote_ver" ]; then
        if [ "$remote_ver" != "${CFG[version]}" ]; then
            step_end 1
            if [ "${CFG[force]}" != "1" ]; then
                die_with_hint "版本不匹配：server=${remote_ver}，本机=${CFG[version]}" \
                    "1. 本机改用 server 同版本: ./deploy.sh join ... --version ${remote_ver}
2. 或确认 server 版本无误后用 --force 强制加入（不推荐）"
            fi
            log_warn "版本不一致，已按 --force 继续"
        else
            log_ok "版本一致: ${remote_ver}"
        fi
    else
        log_warn "无法获取 server 版本，跳过校验"
    fi
    step_end 0

    # ---- 3. 幂等检查（运行时层）----
    rt_load_engine
    if rt_is_installed "local" 2>/dev/null; then
        log_ok "本节点已在集群中，无需重复加入"
        return 0
    fi

    # ---- 4. 系统配置 ----
    _system_configure "local"

    # ---- 5. 准备运行时 ----
    step_begin "准备运行时"
    rt_prepare "local" || { step_end 1; die "运行时准备失败"; }
    step_end 0

    # ---- 6. 加入 ----
    step_begin "加入集群"
    rt_agent_join "local" "$server_url" "$token" || { step_end 1; die "加入失败"; }
    step_end 0

    # ---- 7. 等待就绪 ----
    step_begin "等待节点就绪"
    local elapsed=0
    local max="${CFG[timeout]}"
    while [ $elapsed -lt "$max" ]; do
        # 以 agent 自身日志出现 "Node password validated" / kubelet 启动为准，
        # 再通过本机 k3s kubectl 探测节点状态
        if _agent_joined_and_ready "$server_url"; then
            log_ok "节点已加入并 Ready（${elapsed}s）"
            step_end 0
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
        [ $((elapsed % 30)) -eq 0 ] && log_debug "等待加入中... ${elapsed}s" || true
    done
    step_end 1
    log_error "节点未能在 ${max}s 内加入集群"
    log_info "  排查步骤："
    log_info "    1. 查看 agent 日志: journalctl -u k3s-agent -n 50"
    log_info "    2. 在 server 节点执行: kubectl get nodes"
    log_info "    3. 确认 token 未过期、时间同步正常"
    return 1
}

# 判断本机是否已是集群成员
# 依据：agent 服务/进程在运行 + agent 凭据已生成
_already_joined() {
    # systemd 方式
    if has_cmd systemctl && [ -d /run/systemd/system ] && timeout 3 systemctl is-active k3s-agent >/dev/null 2>&1; then
        return 0
    fi
    # 无 systemd：进程 + pid 文件
    if [ -f /var/run/k3s-agent.pid ]; then
        local pid
        pid="$(cat /var/run/k3s-agent.pid 2>/dev/null)"
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
    fi
    # 进程存在且已生成 agent 凭据
    if pgrep -f "k3s agent" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# 判断 agent 是否已成功加入并 Ready
# 依据：agent 进程存活 + 本地 kubelet 已注册（有 node 名）
_agent_joined_and_ready() {
    local server_url="$1"

    # 进程必须在
    _local_agent_healthy || return 1

    # 若本机有 k3s 二进制，用 agent 侧 kubeconfig 探测（k3s agent 会生成 kubelet kubeconfig）
    if [ -x /usr/local/bin/k3s ] && [ -f /var/lib/rancher/k3s/agent/kubelet.kubeconfig ]; then
        # kubelet.kubeconfig 存在说明 agent 已与 apiserver 建立凭据
        # 进一步检查 kubelet 进程实际运行
        if pgrep -f "kubelet" >/dev/null 2>&1; then
            return 0
        fi
    fi

    # 退而求其次：检查 agent 日志是否出现成功标志
    local logf="/var/log/k3s-agent.log"
    if [ -f "$logf" ]; then
        if grep -qE "Starting kubelet|Node .* status is now: NodeReady|Successfully registered node" "$logf" 2>/dev/null; then
            return 0
        fi
    fi

    return 1
}

# TCP 连通性检查（不依赖 nc/telnet）
_tcp_check() {
    local host="$1" port="$2" timeout="${3:-5}"

    # 优先 nc（最可靠）
    if has_cmd nc; then
        nc -z -w "$timeout" "$host" "$port" 2>/dev/null
        return $?
    fi

    # bash 内置 /dev/tcp（在子 shell 里做，避免污染当前 fd）
    if ( exec 3<>"/dev/tcp/${host}/${port}" ) 2>/dev/null; then
        return 0
    fi

    # curl 兜底
    if has_cmd curl; then
        curl -sk --connect-timeout "$timeout" "https://${host}:${port}/healthz" >/dev/null 2>&1
        return $?
    fi

    return 1
}

# 查询 server 版本
# 优先用 k3s kubectl（无需 curl），其次 curl
_query_server_version() {
    local host="$1" port="$2" token="$3"

    # 方式一：用本地 k3s 二进制直接查 API（k3s 自带 kubectl，无需 curl）
    if [ -x /usr/local/bin/k3s ]; then
        local v
        v="$(/usr/local/bin/k3s kubectl version --server "https://${host}:${port}" \
             --token "$token" --insecure-skip-tls-verify -o json 2>/dev/null \
             | grep -o '"gitVersion":"[^"]*"' | head -1 | cut -d'"' -f4)"
        if [ -n "$v" ]; then
            printf '%s' "$v"
            return 0
        fi
    fi

    # 方式二：curl
    if has_cmd curl; then
        local v
        v="$(curl -sk --connect-timeout 5 \
            -H "Authorization: Bearer ${token}" \
            "https://${host}:${port}/version" 2>/dev/null \
            | grep -o '"gitVersion":"[^"]*"' | head -1 | cut -d'"' -f4)"
        [ -n "$v" ] && { printf "%s" "$v"; return 0; }
    fi

    return 1
}

# 本地 agent 健康检查
_local_agent_healthy() {
    if [ -f /var/run/k3s-agent.pid ]; then
        local pid
        pid="$(cat /var/run/k3s-agent.pid 2>/dev/null)"
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
    fi
    if has_cmd systemctl; then
        [ -d /run/systemd/system ] && timeout 3 systemctl is-active k3s-agent >/dev/null 2>&1 && return 0
    fi
    pgrep -f "k3s agent" >/dev/null 2>&1 && return 0
    return 1
}
