#!/usr/bin/env bash
# =============================================================================
# install.sh - 安装主流程
#
# 覆盖需求：
#   FR-01-1 单节点部署
#   FR-01-2 多节点一键部署
#   FR-01-3 多节点分段部署
#   FR-05   幂等、失败处理、回滚
# =========================================================================

if [ -n "${__DK_INSTALL_SH:-}" ]; then return 0; fi
__DK_INSTALL_SH=1

# 安装步骤状态（用于幂等与 resume）
declare -gA STEP_STATE=()

_state_load() {
    [ -f "$DK_STATE_FILE" ] || return 0
    local line
    while IFS='=' read -r k v; do
        [ -n "$k" ] && STEP_STATE[$k]="$v"
    done < "$DK_STATE_FILE" 2>/dev/null
}

_state_save() {
    local k
    : > "$DK_STATE_FILE" 2>/dev/null
    for k in "${!STEP_STATE[@]}"; do
        printf '%s=%s\n' "$k" "${STEP_STATE[$k]}" >> "$DK_STATE_FILE"
    done
}

_state_mark() {
    STEP_STATE["$1"]="$2"
    _state_save
}

# -----------------------------------------------------------------------------
# 节点级状态记录（用于 --resume）
#
# state.json 中按 <ip>=<阶段> 记录，阶段：
#   prepared  -> 运行时已就绪
#   server    -> 控制平面已初始化
#   joined    -> 已加入集群
# -----------------------------------------------------------------------------
_state_node_done() {
    local ip="$1" stage="$2"
    [ "${STEP_STATE["node:${ip}"]:-}" = "$stage" ] && return 0
    # 已完成更高阶段也视为完成
    case "${STEP_STATE["node:${ip}"]:-}" in
        joined) return 0 ;;      # 已加入，prepared/server 都算完成
        server) [ "$stage" = "prepared" ] || [ "$stage" = "server" ] && return 0 ;;
    esac
    return 1
}

_state_node_mark() {
    local ip="$1" stage="$2"
    STEP_STATE["node:${ip}"]="$stage"
    _state_save
}

# 判断是否应该跳过（--resume 且该节点该阶段已完成）
_should_skip() {
    local ip="$1" stage="$2"
    [ "${CFG[resume]}" = "1" ] || return 1
    _state_node_done "$ip" "$stage"
}

# =============================================================================
# 系统配置（swap、内核模块、sysctl）—— 可自动修复
# =============================================================================
_system_configure() {
    local node="$1"
    step_begin "系统配置"

    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] 将配置 swap、内核模块、sysctl"
        step_end 0
        return 0
    fi

    # 关闭 swap
    remote_exec "$node" "swapoff -a 2>/dev/null; sed -i '/[[:space:]]swap[[:space:]]/s/^\([^#]\)/#\1/' /etc/fstab 2>/dev/null; true"

    # 内核模块
    remote_exec "$node" "modprobe overlay 2>/dev/null; modprobe br_netfilter 2>/dev/null
        mkdir -p /etc/modules-load.d
        printf 'overlay\nbr_netfilter\n' > /etc/modules-load.d/k8s.conf"

    # sysctl
    remote_exec "$node" "cat > /etc/sysctl.d/99-kubernetes.conf <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null 2>&1 || true"

    step_end 0
}

# =============================================================================
# 单节点部署
# =============================================================================
_install_single() {
    local node="local"
    local start_ts; start_ts="$(date +%s)"

    _system_configure "$node"

    step_begin "准备运行时"
    rt_prepare "$node" || { step_end 1; return 1; }
    step_end 0

    step_begin "初始化控制平面"
    rt_server_init "$node" || { step_end 1; return 1; }
    step_end 0

    step_begin "等待节点就绪"
    rt_wait_ready "$node" "${CFG[timeout]}" || { step_end 1; return 1; }
    step_end 0

    _install_post "$node" "$start_ts"
    return 0
}

# 安装后处理：组件、kubeconfig、报告
_install_post() {
    local node="$1" start_ts="$2"

    # 可选组件
    _install_optional_components "$node"

    # 导出 kubeconfig
    if [ -n "${CFG[kubeconfig_out]:-}" ]; then
        step_begin "导出 kubeconfig"
        local kc
        kc="$(rt_kubeconfig "$node")"
        remote_exec_capture "$node" "cat ${kc}"
        if [ -n "$RET" ]; then
            mkdir -p "$(dirname "${CFG[kubeconfig_out]}")" 2>/dev/null
            printf '%s\n' "$RET" > "${CFG[kubeconfig_out]}"
            chmod "${CFG[kubeconfig_mode]}" "${CFG[kubeconfig_out]}" 2>/dev/null
            log_ok "kubeconfig 已导出: ${CFG[kubeconfig_out]}"
        fi
        step_end 0
    fi

    # 汇总
    local dur=$(( $(date +%s) - start_ts ))
    log_info ""
    log_info "${C_BOLD}========== 部署完成（${dur}s）==========${C_RESET}"
    _install_summary "$node"

    # 报告
    _write_deploy_report "$node" "$dur"
}

_install_summary() {
    local node="$1"
    local kc
    kc="$(rt_kubeconfig "$node")"

    local token
    token="$(rt_get_agent_token "$node")"

    # 确定本机 IP（优先用户指定，其次自动探测）
    local my_ip="${CFG[node_ip]:-}"
    if [ -z "$my_ip" ]; then
        remote_exec_capture "$node" "hostname -I 2>/dev/null | awk '{print \$1}'"
        my_ip="$RET"
    fi
    [ -z "$my_ip" ] && my_ip="<本机IP>"

    log_info "集群名称: ${CFG[cluster_name]}"
    log_info "集群版本: ${CFG[engine]} ${CFG[version]}"
    log_info "接入地址: https://${my_ip}:${CFG[api_port]}"
    log_info "kubeconfig: ${kc}"
    log_info "配置指纹: $(config_fingerprint)"
    log_info ""
    log_info "${C_BOLD}节点加入命令（在 agent 节点执行）：${C_RESET}"
    # token 属于敏感信息：完整值写入报告文件，终端显示打码
    log_info "  ./deploy.sh join --server https://${my_ip}:${CFG[api_port]} --token <见报告文件>"
    log_info "  （完整 token 已保存到部署报告的「访问信息」章节）"
    log_info ""
    log_info "${C_BOLD}验证集群：${C_RESET}"
    log_info "  ${CFG[engine]} kubectl --kubeconfig ${kc} get nodes"

    # 供报告使用
    _DK_JOIN_TOKEN="$token"
    _DK_JOIN_IP="$my_ip"
}

_write_deploy_report() {
    local node="$1" dur="$2"
    mkdir -p "$DK_REPORT_DIR" 2>/dev/null
    local rpt="${DK_REPORT_DIR}/deploy-report-$(timestamp).md"
    {
        echo "# 部署报告"
        echo ""
        echo "| 项目 | 内容 |"
        echo "|---|---|"
        echo "| 集群名称 | ${CFG[cluster_name]} |"
        echo "| 引擎 | ${CFG[engine]} ${CFG[version]} |"
        echo "| 部署模式 | ${CFG[mode]} |"
        echo "| 执行方式 | ${CFG[execute]} |"
        echo "| 耗时 | ${dur}s |"
        echo "| 完成时间 | $(date '+%Y-%m-%d %H:%M:%S') |"
        echo "| 配置指纹 | $(config_fingerprint) |"
        echo ""
        echo "## 网络"
        echo ""
        echo "| 项目 | 值 |"
        echo "|---|---|"
        echo "| Pod 网段 | ${CFG[pod_cidr]} |"
        echo "| Service 网段 | ${CFG[service_cidr]} |"
        echo "| API 端口 | ${CFG[api_port]} |"
        echo "| CNI | ${CFG[cni]} |"
        echo ""
        echo "## 组件"
        echo ""
        echo "| 组件 | 状态 |"
        echo "|---|---|"
        echo "| 指标采集 | $([ "${CFG[with_metrics]}" = "1" ] && echo 已安装 || echo 未安装) |"
        echo "| 监控看板 | $([ "${CFG[with_dashboard]}" = "1" ] && echo 已安装 || echo 未安装) |"
        echo "| 日志采集 | $([ "${CFG[with_logs]}" = "1" ] && echo 已安装 || echo 未安装) |"
        echo ""
        echo "## 日志"
        echo ""
        echo "- 运行日志: \`${DK_LOGFILE:-无}\`"
        echo "- 生效配置: \`${DK_REPORT_DIR}/effective-config.yaml\`"
        echo ""
        echo "## 访问信息"
        echo ""
        echo "> 本报告含敏感信息，请妥善保管，勿提交到代码仓库。"
        echo ""
        echo "\`\`\`"
        echo "集群接入地址: https://${_DK_JOIN_IP:-<IP>}:${CFG[api_port]}"
        echo "kubeconfig:   $(rt_kubeconfig "$node" 2>/dev/null)"
        echo "配置指纹:      $(config_fingerprint)"
        echo ""
        echo "加入令牌（agent 节点使用）:"
        echo "${_DK_JOIN_TOKEN:-}"
        echo ""
        echo "在 agent 节点执行:"
        echo "  ./deploy.sh join --server https://${_DK_JOIN_IP:-<IP>}:${CFG[api_port]} --token ${_DK_JOIN_TOKEN:-}"
        echo "\`\`\`"
    } > "$rpt"
    chmod 600 "$rpt" 2>/dev/null
    log_info "部署报告: ${rpt}"
}

# 可选组件
_install_optional_components() {
    local node="$1"
    [ "${CFG[with_metrics]}" = "1" ] || [ "${CFG[with_dashboard]}" = "1" ] || [ "${CFG[with_logs]}" = "1" ] || return 0
    if declare -f components_install_all >/dev/null 2>&1; then
        step_begin "安装可选组件"
        components_install_all "$node" || log_warn "可选组件安装部分失败，集群本身不受影响"
        step_end 0
    else
        log_warn "组件模块尚未就绪，跳过可选组件安装"
    fi
}

# =============================================================================
# 多节点部署
# =============================================================================

# 节点结果表
declare -gA NODE_RESULT=()
declare -gA NODE_REASON=()

_node_ok()   { NODE_RESULT["$1"]="成功"; NODE_REASON["$1"]="${2:-}"; }
_node_fail() { NODE_RESULT["$1"]="失败"; NODE_REASON["$1"]="$2"; }
_node_skip() { NODE_RESULT["$1"]="跳过"; NODE_REASON["$1"]="${2:-}"; }

_install_multi() {
    local start_ts; start_ts="$(date +%s)"

    if [ "$NODE_COUNT" -eq 0 ]; then
        die_with_hint "多节点模式需要节点清单" "在配置文件中定义 nodes: 或使用 -c config/cluster.yaml"
    fi

    # 1. 找 server 节点
    local server_ip=""
    local i
    for ((i = 0; i < NODE_COUNT; i++)); do
        if [ "${NODES[$i.role]}" = "server" ]; then
            server_ip="${NODES[$i.ip]}"
            break
        fi
    done
    [ -z "$server_ip" ] && die_with_hint "节点清单中没有 server 角色节点" "至少需要一个 role: server"

    log_info "Server 节点: ${server_ip}"
    log_info "节点总数: ${NODE_COUNT}"

    # 2. 连通性预检
    step_begin "节点连通性预检"
    local reachable=1
    for ((i = 0; i < NODE_COUNT; i++)); do
        local ip="${NODES[$i.ip]}"
        if remote_test "$ip"; then
            log_ok "[${ip}] 可连接"
        else
            _node_fail "$ip" "SSH 连接失败"
            reachable=0
        fi
    done
    step_end $(( reachable ? 0 : 1 ))

    # 3. 系统配置（所有节点）
    step_begin "配置系统环境"
    for ((i = 0; i < NODE_COUNT; i++)); do
        local ip="${NODES[$i.ip]}"
        [ "${NODE_RESULT[$ip]:-}" = "失败" ] && continue
        if _should_skip "$ip" "prepared"; then
            log_info "[${ip}] 已完成（--resume），跳过"
            _node_ok "$ip"
            continue
        fi
        if _system_configure "$ip"; then
            _node_ok "$ip"
        else
            _node_fail "$ip" "系统配置失败"
        fi
    done
    step_end 0

    # 4. 准备运行时（所有节点）
    step_begin "准备运行时"
    for ((i = 0; i < NODE_COUNT; i++)); do
        local ip="${NODES[$i.ip]}"
        [ "${NODE_RESULT[$ip]:-}" = "失败" ] && continue
        if _should_skip "$ip" "prepared"; then
            log_info "[${ip}] 运行时已就绪（--resume），跳过"
            _node_ok "$ip"
            continue
        fi
        if rt_prepare "$ip"; then
            log_ok "[${ip}] 运行时就绪"
            _node_ok "$ip"
            _state_node_mark "$ip" "prepared"
        else
            _node_fail "$ip" "运行时准备失败"
        fi
    done
    step_end 0

    # 5. server 初始化
    step_begin "初始化控制平面"
    if [ "${NODE_RESULT[$server_ip]:-}" = "失败" ]; then
        step_end 1
        _multi_summary
        return 1
    fi
    if _should_skip "$server_ip" "server"; then
        log_info "[${server_ip}] 控制平面已初始化（--resume），跳过"
        _node_ok "$server_ip"
    elif rt_server_init "$server_ip"; then
        log_ok "[${server_ip}] 控制平面就绪"
        _node_ok "$server_ip"
        _state_node_mark "$server_ip" "server"
    else
        _node_fail "$server_ip" "控制平面初始化失败"
        step_end 1
        _multi_summary
        return 1
    fi
    step_end 0

    # 6. 取 token
    local token
    token="$(rt_get_agent_token "$server_ip")"
    if [ -z "$token" ] && [ "$DK_DRY_RUN" != "1" ]; then
        _node_fail "$server_ip" "无法获取 token"
        _multi_summary
        return 1
    fi
    secret_register "$token"

    # 7. agent 加入
    step_begin "加入工作节点"
    local server_url="https://${server_ip}:${CFG[api_port]}"
    for ((i = 0; i < NODE_COUNT; i++)); do
        local ip="${NODES[$i.ip]}"
        [ "${NODES[$i.role]}" = "server" ] && continue
        [ "${NODE_RESULT[$ip]:-}" = "失败" ] && continue

        if _should_skip "$ip" "joined"; then
            log_info "[${ip}] 已加入集群（--resume），跳过"
            _node_ok "$ip"
            continue
        fi
        if rt_agent_join "$ip" "$server_url" "$token"; then
            log_ok "[${ip}] 已提交加入"
            _node_ok "$ip"
            _state_node_mark "$ip" "joined"
        else
            _node_fail "$ip" "加入集群失败"
        fi
    done
    step_end 0

    # 8. 等待全部 Ready
    step_begin "等待节点就绪"
    rt_wait_ready "$server_ip" "${CFG[timeout]}" || log_warn "部分节点可能未就绪"
    step_end 0

    # 9. 打标签
    _apply_node_labels "$server_ip"

    # 10. 汇总
    local dur=$(( $(date +%s) - start_ts ))
    _multi_summary
    _install_optional_components "$server_ip"
    _write_deploy_report "$server_ip" "$dur"
}

_apply_node_labels() {
    local server_ip="$1"
    local i
    for ((i = 0; i < NODE_COUNT; i++)); do
        local ip="${NODES[$i.ip]}"
        local labels="${NODES[$i.labels]:-}"
        [ -z "$labels" ] && continue
        [ "${NODE_RESULT[$ip]:-}" = "失败" ] && continue
        # labels 形如 "zone: a" 或 "zone=a"
        local l
        l="$(echo "$labels" | tr ',' ' ' | sed 's/:/=/g')"
        rt_kubectl "$server_ip" "label node ${ip} ${l} --overwrite" 2>/dev/null || \
            log_warn "[${ip}] 标签设置失败: ${l}"
    done
}

_multi_summary() {
    log_info ""
    log_info "${C_BOLD}========== 节点汇总 ==========${C_RESET}"
    printf '%-18s %-8s %-6s %s\n' "节点" "角色" "结果" "说明" >&2
    printf '%-18s %-8s %-6s %s\n' "----" "----" "----" "----" >&2
    local i
    for ((i = 0; i < NODE_COUNT; i++)); do
        local ip="${NODES[$i.ip]}"
        local res="${NODE_RESULT[$ip]:-跳过}"
        local color="$C_GREEN"
        [ "$res" = "失败" ] && color="$C_RED"
        [ "$res" = "跳过" ] && color="$C_YELLOW"
        printf '%-18s %-8s %s%-6s%s %s\n' "$ip" "${NODES[$i.role]}" "$color" "$res" "$C_RESET" "${NODE_REASON[$ip]:-}" >&2
    done
    log_info ""

    # 失败的返回非零
    local ip
    for ip in "${!NODE_RESULT[@]}"; do
        [ "${NODE_RESULT[$ip]}" = "失败" ] && return 1
    done
    return 0
}

# =============================================================================
# 入口
# =============================================================================
install_main() {
    log_info "集群: ${CFG[cluster_name]}  引擎: ${CFG[engine]} ${CFG[version]}  模式: ${CFG[mode]}"

    if [ "$DK_DRY_RUN" = "1" ]; then
        log_warn "dry-run 模式：只打印将要执行的操作，不做任何变更"
    fi

    rt_load_engine
    _state_load

    # --resume：读取上次失败状态；非 resume 时清空旧状态
    if [ "${CFG[resume]}" = "1" ]; then
        if [ -s "$DK_STATE_FILE" ]; then
            local done_n
            done_n="$(grep -c '^node:' "$DK_STATE_FILE" 2>/dev/null || echo 0)"
            log_info "断点续跑：检测到 ${done_n} 个节点已完成，将跳过"
        else
            log_warn "未找到状态文件，将从头执行"
        fi
    else
        rm -f "$DK_STATE_FILE" 2>/dev/null
        STEP_STATE=()
    fi

    # 前置检查
    if [ "${CFG[skip_precheck]}" != "1" ]; then
        precheck_run || {
            local rc=$?
            if [ "$DK_ASSUME_YES" = "1" ] || confirm "前置检查有失败项，是否继续？" "n"; then
                log_warn "用户选择忽略检查失败继续"
            else
                die "前置检查未通过，已中止" "$rc"
            fi
        }
    else
        log_warn "已跳过前置检查（--skip-precheck）"
    fi

    # 幂等检查（仅单节点本地模式）
    if [ "${CFG[mode]}" = "single" ] && [ "${CFG[force]}" != "1" ]; then
        if rt_is_installed "local" 2>/dev/null; then
            log_ok "集群已存在，无需重复部署"
            log_info "  如需重装，请先执行: ./deploy.sh uninstall --all"
            return 0
        fi
    fi

    # 分发
    case "${CFG[mode]}" in
        single) _install_single ;;
        multi)  _install_multi ;;
        *) die "未知模式: ${CFG[mode]}" ;;
    esac
}
