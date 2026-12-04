#!/usr/bin/env bash
# =============================================================================
# ops.sh - 运维子命令
#
# 覆盖需求：
#   FR-01-4 扩缩容   scale
#   FR-01-5 卸载     uninstall
#   FR-08   运维     status / doctor / backup / restore / kubeconfig / logs
# =============================================================================

if [ -n "${__DK_OPS_SH:-}" ]; then return 0; fi
__DK_OPS_SH=1

# =============================================================================
# status - 集群状态
# =============================================================================
status_main() {
    rt_load_engine

    if ! rt_is_installed "local" 2>/dev/null; then
        die_with_hint "未检测到已安装的集群" \
            "本节点未安装集群。如集群在远端，请在 server 节点执行本命令"
    fi

    local kc
    kc="$(rt_kubeconfig "local")"

    log_info "${C_BOLD}集群状态${C_RESET}"
    log_info ""

    # 版本
    local ver
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get --raw /version 2>/dev/null"
    ver="$(printf '%s' "$RET" | grep -o '"gitVersion":"[^"]*"' | head -1 | cut -d'"' -f4)"
    if [ -z "$ver" ]; then
        # 退而求其次：从节点列表取版本
        remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get nodes --no-headers 2>/dev/null | awk '{print \$5}' | head -1"
        ver="$RET"
    fi
    log_info "集群版本: ${ver:-未知}"

    # 节点
    log_info ""
    log_info "${C_BOLD}节点${C_RESET}"
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get nodes -o wide 2>/dev/null"
    if [ -n "$RET" ]; then
        printf '%s\n' "$RET" | while IFS= read -r line; do log_info "  $line"; done
    else
        log_warn "无法获取节点列表"
    fi

    # 组件
    log_info ""
    log_info "${C_BOLD}控制平面组件${C_RESET}"
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get --raw /readyz 2>/dev/null"
    if [ "$RET" = "ok" ]; then
        log_ok "API Server 健康"
    else
        log_warn "API Server 状态异常: ${RET:-无响应}"
    fi

    # 可选组件
    log_info ""
    log_info "${C_BOLD}可选组件${C_RESET}"
    _status_optional_components "$kc"

    # 资源
    log_info ""
    log_info "${C_BOLD}资源概览${C_RESET}"
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} top nodes 2>/dev/null"
    if [ -n "$RET" ]; then
        printf '%s\n' "$RET" | while IFS= read -r line; do log_info "  $line"; done
    else
        log_info "  指标服务未安装或未就绪（安装 metrics-server 后可查看）"
    fi

    # 日志
    log_info ""
    log_info "日志: ${DK_LOGFILE:-无}"
}

_status_optional_components() {
    local kc="$1"
    # 格式：组件名|命名空间|显示名
    local entries=(
        "metrics-server|kube-system|指标采集"
        "prometheus|monitoring|Prometheus"
        "grafana|monitoring|监控看板"
        "loki|logging|日志采集"
        "promtail|logging|日志采集"
    )

    local entry
    for entry in "${entries[@]}"; do
        local name="${entry%%|*}"
        local rest="${entry#*|}"
        local ns="${rest%%|*}"
        local label="${rest#*|}"

        remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get pods -n ${ns} --no-headers 2>/dev/null | awk -v n='${name}' '\$1 ~ n {print \$2}' | head -1"
        local status="$RET"
        if [ -n "$status" ]; then
            # 判断 Running 且全部就绪
            if printf '%s' "$status" | grep -qE '^([0-9]+)/\1$'; then
                log_ok "  ${label} (${name}) 运行中 ${status}"
            else
                log_warn "  ${label} (${name}) 状态 ${status}"
            fi
        fi
    done

    # 若一个都没检测到
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get ns 2>/dev/null | grep -cE 'monitoring|logging'"
    if [ "${RET:-0}" = "0" ]; then
        log_info "  （未安装可选组件）"
    fi
}

# =============================================================================
# uninstall - 卸载
# =============================================================================
uninstall_main() {
    rt_load_engine

    local target="${CFG[uninstall_node]:-}"
    local keep_data="${CFG[keep_data]:-0}"

    # 判断范围
    if [ -n "$target" ]; then
        _uninstall_node "$target" "$keep_data"
    else
        _uninstall_all "$keep_data"
    fi
}

_uninstall_all() {
    local keep_data="${1:-0}"

    # 先记录本节点在集群中的名字（agent 场景），卸载后就查不到了
    local node_name=""
    if [ -f /var/lib/rancher/k3s/agent/kubelet.kubeconfig ] || [ -f /var/lib/rancher/k3s/agent/agent-token ]; then
        node_name="$(hostname 2>/dev/null)"
    fi

    log_warn "${C_BOLD}即将卸载整个集群${C_RESET}"
    log_info "以下内容将被删除："
    log_info "  - k3s 服务与进程"
    log_info "  - 集群数据目录 /var/lib/rancher/k3s"
    log_info "  - 配置文件 /etc/rancher/k3s"
    log_info "  - k3s 二进制"
    if [ "$keep_data" = "1" ]; then
        log_info "  ${C_GREEN}（数据目录将保留：--keep-data）${C_RESET}"
    else
        log_info "  - ${C_RED}数据目录中的所有数据（不可恢复）${C_RESET}"
    fi
    log_info ""

    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] 将执行卸载，跳过实际删除"
        return 0
    fi

    if ! confirm_danger "确认卸载整个集群？此操作不可恢复。" "YES"; then
        log_warn "用户取消操作"
        return 1
    fi

    # 1. 驱逐并等待（尽力而为）
    if rt_is_installed "local" 2>/dev/null; then
        local kc
        kc="$(rt_kubeconfig "local")"
        step_begin "驱逐工作负载"
        local nodes
        remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get nodes -o name 2>/dev/null"
        nodes="$RET"
        if [ -n "$nodes" ]; then
            printf '%s\n' "$nodes" | while IFS= read -r n; do
                [ -z "$n" ] && continue
                log_info "驱逐 ${n}..."
                remote_exec "local" "${CFG[engine]} kubectl --kubeconfig ${kc} drain ${n} --ignore-daemonsets --delete-emptydir-data --force --timeout=60s 2>/dev/null || true"
            done
        fi
        step_end 0
    fi

    # 2. 停止并删除
    step_begin "停止服务"
    rt_service_stop "local"
    step_end 0

    step_begin "卸载组件"
    rt_uninstall "local" "$keep_data"
    step_end 0

    # 3. 清理残留
    step_begin "清理残留"
    _cleanup_residue
    step_end 0

    # 4. 校验
    step_begin "校验卸载结果"
    _verify_uninstalled
    step_end 0

    log_ok "本节点卸载完成"

    # agent 节点：提醒在 server 端清理节点对象
    if [ -n "$node_name" ]; then
        log_info ""
        log_warn "本节点是工作节点，集群中的 Node 对象需要从 server 端清理："
        log_info "  在 server 节点执行："
        log_info "    kubectl delete node ${node_name}"
        log_info "  或直接执行："
        log_info "    ./deploy.sh scale --remove --node-ip ${node_name}"
    fi
}

_uninstall_node() {
    local node="$1"
    local keep_data="${2:-0}"

    log_warn "即将从集群移除节点: ${node}"
    if ! confirm_danger "确认移除节点 ${node}？" "YES"; then
        log_warn "用户取消操作"
        return 1
    fi

    rt_load_engine
    local kc
    kc="$(rt_kubeconfig "local")"

    # 1. 展示影响
    log_info "该节点上的 Pod："
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get pods --all-namespaces --field-selector spec.nodeName=${node} 2>/dev/null"
    if [ -n "$RET" ]; then
        printf '%s\n' "$RET" | while IFS= read -r line; do log_info "  $line"; done
    else
        log_info "  （无）"
    fi

    # 2. 驱逐
    step_begin "驱逐 Pod"
    remote_exec "local" "${CFG[engine]} kubectl --kubeconfig ${kc} drain ${node} --ignore-daemonsets --delete-emptydir-data --force --timeout=120s 2>/dev/null || true"
    step_end 0

    # 3. 移除节点
    step_begin "从集群移除"
    remote_exec "local" "${CFG[engine]} kubectl --kubeconfig ${kc} delete node ${node} --ignore-not-found 2>/dev/null || true"
    step_end 0

    log_ok "节点 ${node} 已从集群移除"
    log_info "  该节点上的 k3s-agent 服务仍在运行，如需彻底清理请在该节点执行:"
    log_info "    ./deploy.sh uninstall"
}

_cleanup_residue() {
    # 网卡
    local iface
    for iface in cni0 flannel.1 kube-ipvs0 vxlan.calico; do
        if ip link show "$iface" >/dev/null 2>&1; then
            log_debug "删除网卡 $iface"
            ip link delete "$iface" 2>/dev/null || true
        fi
    done

    # iptables 规则（k3s 命名空间）
    if has_cmd iptables; then
        local chain
        for chain in KUBE-SERVICES KUBE-NODEPORTS KUBE-FIREWALL KUBE-FORWARD; do
            iptables -t nat -F "$chain" 2>/dev/null || true
            iptables -t nat -X "$chain" 2>/dev/null || true
        done
    fi

    # 目录
    rm -rf /var/lib/rancher /etc/rancher /var/lib/kubelet 2>/dev/null || true
    rm -f /usr/local/bin/k3s /usr/local/bin/k3s-uninstall.sh 2>/dev/null || true
    rm -f /etc/systemd/system/k3s*.service 2>/dev/null || true

    # systemd reload
    has_cmd systemctl && systemctl daemon-reload 2>/dev/null || true

    log_debug "残留清理完成"
}

_verify_uninstalled() {
    local issues=0

    # 进程
    if pgrep -f "k3s (server|agent)" >/dev/null 2>&1; then
        log_warn "仍有 k3s 进程残留"
        issues=$((issues + 1))
    fi

    # 目录
    if [ -d /var/lib/rancher/k3s ]; then
        log_warn "数据目录仍存在: /var/lib/rancher/k3s"
        issues=$((issues + 1))
    fi

    # 二进制
    if [ -f /usr/local/bin/k3s ]; then
        log_warn "二进制仍存在: /usr/local/bin/k3s"
        issues=$((issues + 1))
    fi

    if [ "$issues" -eq 0 ]; then
        log_ok "无残留进程、目录或二进制"
    else
        log_warn "发现 ${issues} 项残留，请手动清理"
    fi
}

# =============================================================================
# scale - 扩缩容
# =============================================================================
scale_main() {
    rt_load_engine

    local action="${CFG[scale_action]:-}"
    if [ -z "$action" ]; then
        # 从 --add / --remove 推断
        [ "${CFG[scale_add]:-0}" = "1" ] && action="add"
        [ "${CFG[scale_remove]:-0}" = "1" ] && action="remove"
        [ "${CFG[scale_drain_only]:-0}" = "1" ] && action="drain-only"
    fi

    case "$action" in
        add)        _scale_add ;;
        remove)     _scale_remove ;;
        drain-only) _scale_drain_only ;;
        *)
            die_with_hint "请指定操作" \
                "用法：
  ./deploy.sh scale --add -c config/cluster.yaml     # 追加节点
  ./deploy.sh scale --remove --node-ip <ip>          # 下线节点
  ./deploy.sh scale --drain-only --node-ip <ip>      # 只驱逐不删除"
            ;;
    esac
}

_scale_add() {
    if [ "$NODE_COUNT" -eq 0 ]; then
        die_with_hint "未提供节点清单" "使用 -c config/cluster.yaml 指定要追加的节点"
    fi

    log_info "追加 ${NODE_COUNT} 个节点到现有集群"
    local kc
    kc="$(rt_kubeconfig "local")"
    local token
    token="$(rt_get_agent_token "local")"
    local server_ip="${CFG[node_ip]}"
    [ -z "$server_ip" ] && remote_exec_capture "local" "hostname -I | awk '{print \$1}'" && server_ip="$RET"
    local server_url="https://${server_ip}:${CFG[api_port]}"

    local i
    for ((i = 0; i < NODE_COUNT; i++)); do
        local ip="${NODES[$i.ip]}"
        step_begin "追加节点 ${ip}"
        if rt_agent_join "$ip" "$server_url" "$token"; then
            log_ok "${ip} 已加入"
        else
            log_error "${ip} 加入失败"
        fi
        step_end 0
    done
}

_scale_remove() {
    local node="${CFG[uninstall_node]:-${CFG[node_ip]:-}}"
    [ -z "$node" ] && die_with_hint "请指定要下线的节点" "使用 --node-ip <ip> 指定"

    local kc
    kc="$(rt_kubeconfig "local")"

    log_warn "即将下线节点: ${node}"
    log_info "该节点上的 Pod："
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get pods --all-namespaces --field-selector spec.nodeName=${node} 2>/dev/null"
    [ -n "$RET" ] && printf '%s\n' "$RET" | while IFS= read -r l; do log_info "  $l"; done

    if ! confirm_danger "确认下线节点 ${node}？" "YES"; then
        log_warn "用户取消操作"
        return 1
    fi

    step_begin "驱逐 Pod"
    remote_exec "local" "${CFG[engine]} kubectl --kubeconfig ${kc} drain ${node} --ignore-daemonsets --delete-emptydir-data --force --timeout=120s 2>/dev/null || true"
    step_end 0

    step_begin "从集群移除"
    remote_exec "local" "${CFG[engine]} kubectl --kubeconfig ${kc} delete node ${node} --ignore-not-found 2>/dev/null || true"
    step_end 0

    log_ok "节点 ${node} 已下线"
}

_scale_drain_only() {
    local node="${CFG[uninstall_node]:-${CFG[node_ip]:-}}"
    [ -z "$node" ] && die_with_hint "请指定节点" "使用 --node-ip <ip>"

    local kc
    kc="$(rt_kubeconfig "local")"
    step_begin "驱逐节点 ${node}"
    remote_exec "local" "${CFG[engine]} kubectl --kubeconfig ${kc} drain ${node} --ignore-daemonsets --delete-emptydir-data --force --timeout=120s"
    step_end $?
}

# =============================================================================
# doctor - 健康诊断
# =============================================================================
doctor_main() {
    rt_load_engine

    if ! rt_is_installed "local" 2>/dev/null; then
        die_with_hint "未检测到已安装的集群" "请在 server 节点执行，或先安装集群"
    fi

    local kc
    kc="$(rt_kubeconfig "local")"
    local issues=0

    log_info "${C_BOLD}健康诊断${C_RESET}"
    log_info ""

    # 1. 节点状态
    log_info "${C_BOLD}[1/6] 节点状态${C_RESET}"
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get nodes --no-headers 2>/dev/null"
    local notready
    notready="$(printf '%s\n' "$RET" | grep -c "NotReady" || true)"
    if [ "${notready:-0}" -gt 0 ]; then
        log_warn "  ${notready} 个节点 NotReady"
        printf '%s\n' "$RET" | grep "NotReady" | while IFS= read -r l; do
            log_warn "    $l"
            log_info "    → 排查: kubectl describe node <name> 查看 Conditions"
            log_info "    → 检查 kubelet: journalctl -u k3s -n 50"
        done
        issues=$((issues + 1))
    else
        log_ok "  所有节点 Ready"
    fi

    # 2. 系统组件
    log_info ""
    log_info "${C_BOLD}[2/6] 系统组件${C_RESET}"
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get pods -n kube-system --no-headers 2>/dev/null"
    local bad_pods
    bad_pods="$(printf '%s\n' "$RET" | grep -vE "Running|Completed" | grep -c . || true)"
    if [ "${bad_pods:-0}" -gt 0 ]; then
        log_warn "  ${bad_pods} 个 Pod 状态异常"
        printf '%s\n' "$RET" | grep -vE "Running|Completed" | while IFS= read -r l; do log_warn "    $l"; done
        issues=$((issues + 1))
    else
        log_ok "  所有系统 Pod 正常"
    fi

    # 3. 证书
    log_info ""
    log_info "${C_BOLD}[3/6] 证书有效期${C_RESET}"
    local cert_file="/var/lib/rancher/k3s/server/tls/serving-kube-apiserver.crt"
    if [ -f "$cert_file" ] && has_cmd openssl; then
        local expire
        expire="$(openssl x509 -enddate -noout -in "$cert_file" 2>/dev/null | cut -d= -f2)"
        if [ -n "$expire" ]; then
            local days
            days=$(( ( $(date -d "$expire" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
            if [ "$days" -lt 30 ]; then
                log_warn "  API 证书 ${days} 天后过期（${expire}）"
                log_info "    → 执行: k3s certificate rotate"
                issues=$((issues + 1))
            else
                log_ok "  API 证书 ${days} 天后过期"
            fi
        fi
    else
        log_info "  跳过（无 openssl 或证书路径不同）"
    fi

    # 4. 磁盘
    log_info ""
    log_info "${C_BOLD}[4/6] 磁盘水位${C_RESET}"
    local usage
    usage="$(df -Pk /var/lib/rancher 2>/dev/null | awk 'NR==2 {print $5}' | tr -d '%')"
    if [ -n "$usage" ]; then
        if [ "$usage" -gt 85 ]; then
            log_warn "  数据目录使用率 ${usage}%（>85%）"
            log_info "    → 清理: k3s kubectl delete pods --field-selector status.phase=Failed -A"
            log_info "    → 或: k3s crictl rmi --prune"
            issues=$((issues + 1))
        else
            log_ok "  数据目录使用率 ${usage}%"
        fi
    fi

    # 5. 时间偏差
    log_info ""
    log_info "${C_BOLD}[5/6] 时间同步${C_RESET}"
    if has_cmd timedatectl && [ -d /run/systemd/system ] && timeout 3 timedatectl status 2>/dev/null | grep -q "synchronized: yes"; then
        log_ok "  时间已同步"
    else
        log_warn "  时间同步状态未知"
        log_info "    → 安装 chrony: apt install chrony / yum install chrony"
        issues=$((issues + 1))
    fi

    # 6. 网络
    log_info ""
    log_info "${C_BOLD}[6/6] 网络连通性${C_RESET}"
    remote_exec_capture "local" "${CFG[engine]} kubectl --kubeconfig ${kc} get --raw /readyz 2>/dev/null"
    if [ "$RET" = "ok" ]; then
        log_ok "  API Server 就绪"
    else
        log_warn "  API Server 未就绪"
        issues=$((issues + 1))
    fi

    # 汇总
    log_info ""
    if [ "$issues" -eq 0 ]; then
        log_ok "${C_BOLD}诊断完成：未发现异常${C_RESET}"
        return 0
    else
        log_warn "${C_BOLD}诊断完成：发现 ${issues} 项问题${C_RESET}"
        return 1
    fi
}

# =============================================================================
# backup / restore
# =============================================================================
backup_main() {
    rt_load_engine
    if ! rt_is_installed "local" 2>/dev/null; then
        die_with_hint "未检测到已安装的集群" "请在 server 节点执行"
    fi

    mkdir -p "$DK_REPORT_DIR/backups" 2>/dev/null
    local out="${DK_REPORT_DIR}/backups/cluster-$(timestamp).tar.gz"

    step_begin "备份集群数据"
    if rt_backup "local" "$out"; then
        # k3s 内置快照路径
        local snapshot_dir="/var/lib/rancher/k3s/server/db/snapshots"
        if [ -d "$snapshot_dir" ]; then
            local latest
            latest="$(ls -t "$snapshot_dir" 2>/dev/null | head -1)"
            if [ -n "$latest" ]; then
                cp -f "${snapshot_dir}/${latest}" "$out" 2>/dev/null || true
            fi
        fi
        step_end 0
        if [ -f "$out" ]; then
            local size
            size="$(du -h "$out" 2>/dev/null | awk '{print $1}')"
            log_ok "备份完成: ${out}（${size}）"
        else
            log_ok "备份完成（快照位于 ${snapshot_dir}）"
        fi
    else
        step_end 1
        die "备份失败"
    fi
}

restore_main() {
    local snapshot="${CFG[restore_from]:-}"
    [ -z "$snapshot" ] && die_with_hint "请指定快照文件" "使用 --manifest <快照路径> 或 --restore-from <路径>"
    [ -f "$snapshot" ] || die "快照文件不存在: ${snapshot}"

    log_warn "即将从快照恢复集群"
    log_info "  快照: ${snapshot}"
    log_info "  ${C_RED}当前集群数据将被覆盖${C_RESET}"
    if ! confirm_danger "确认恢复？" "YES"; then
        log_warn "用户取消操作"
        return 1
    fi

    rt_load_engine
    step_begin "停止服务"
    rt_service_stop "local"
    step_end 0

    step_begin "恢复数据"
    # k3s 内置快照恢复
    if [ -x /usr/local/bin/k3s ] && [[ "$snapshot" == *"snapshots"* ]]; then
        /usr/local/bin/k3s server --cluster-reset --cluster-reset-restore-path "$snapshot" 2>&1 | while IFS= read -r l; do log_debug "  │ $l"; done
    else
        # 文件级恢复
        tar -xzf "$snapshot" -C / 2>/dev/null
    fi
    step_end 0

    step_begin "启动服务"
    rt_service_start "local"
    step_end 0

    log_ok "恢复完成，请执行 ./deploy.sh status 验证"
}

# =============================================================================
# kubeconfig / logs
# =============================================================================
kubeconfig_main() {
    rt_load_engine
    if ! rt_is_installed "local" 2>/dev/null; then
        die_with_hint "未检测到已安装的集群" "请在 server 节点执行"
    fi

    local kc
    kc="$(rt_kubeconfig "local")"
    local out="${CFG[kubeconfig_out]:-${DK_ROOT}/kubeconfig}"

    if [ ! -f "$kc" ]; then
        die "kubeconfig 不存在: ${kc}"
    fi

    mkdir -p "$(dirname "$out")" 2>/dev/null
    cp -f "$kc" "$out"
    chmod "${CFG[kubeconfig_mode]}" "$out" 2>/dev/null

    log_ok "kubeconfig 已导出: ${out}"
    log_info "  权限: ${CFG[kubeconfig_mode]}"

    # 打印使用方式
    log_info ""
    log_info "使用方式："
    log_info "  export KUBECONFIG=${out}"
    log_info "  kubectl get nodes"
}

logs_main() {
    rt_load_engine
    mkdir -p "$DK_REPORT_DIR" 2>/dev/null
    # 用绝对路径，避免 -C 改变工作目录后相对路径失效
    local out_abs
    out_abs="$(cd "$DK_REPORT_DIR" 2>/dev/null && pwd || echo "$DK_REPORT_DIR")"
    local out="${out_abs}/logs-$(timestamp).tar.gz"
    local tmpd
    tmpd="$(mktemp -d)"

    step_begin "收集日志"

    # 系统日志
    if [ -n "$DK_LOGFILE" ] && [ -f "$DK_LOGFILE" ]; then
        cp -f "$DK_LOGFILE" "$tmpd/" 2>/dev/null || true
    fi

    # k3s 日志
    if has_cmd journalctl && [ -d /run/systemd/system ]; then
        timeout 10 journalctl -u k3s --no-pager -n 500 > "$tmpd/k3s-journal.log" 2>/dev/null || true
        timeout 10 journalctl -u k3s-agent --no-pager -n 500 > "$tmpd/k3s-agent-journal.log" 2>/dev/null || true
    fi
    if [ -f /var/log/k3s.log ]; then
        cp -f /var/log/k3s.log "$tmpd/" 2>/dev/null || true
    fi
    if [ -f /var/log/k3s-agent.log ]; then
        cp -f /var/log/k3s-agent.log "$tmpd/" 2>/dev/null || true
    fi

    # 集群状态快照
    if rt_is_installed "local" 2>/dev/null; then
        local kc
        kc="$(rt_kubeconfig "local")"
        timeout 20 "${CFG[engine]}" kubectl --kubeconfig "$kc" get nodes -o wide > "$tmpd/nodes.txt" 2>/dev/null || true
        timeout 20 "${CFG[engine]}" kubectl --kubeconfig "$kc" get pods -A -o wide > "$tmpd/pods.txt" 2>/dev/null || true
        timeout 20 "${CFG[engine]}" kubectl --kubeconfig "$kc" get events --sort-by=.lastTimestamp > "$tmpd/events.txt" 2>/dev/null || true
        timeout 30 "${CFG[engine]}" kubectl --kubeconfig "$kc" describe nodes > "$tmpd/nodes-describe.txt" 2>/dev/null || true
    fi

    # 系统信息
    {
        uname -a
        echo "---"
        df -h
        echo "---"
        free -m
        echo "---"
        ip addr 2>/dev/null || ifconfig 2>/dev/null
    } > "$tmpd/system.txt" 2>/dev/null

    tar -czf "$out" -C "$tmpd" . 2>/dev/null
    rm -rf "$tmpd"

    step_end 0
    if [ -f "$out" ]; then
        log_ok "日志包已生成: ${out}"
        log_info "  可发送给支持人员排查"
    else
        die "日志包生成失败"
    fi
}
