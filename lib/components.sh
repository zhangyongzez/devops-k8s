#!/usr/bin/env bash
# =============================================================================
# components.sh - 可选组件（需求 FR-07）
#
# 设计要点：
#   - 全部使用静态 YAML 清单，不依赖 Helm
#   - 失败隔离：组件装不上不影响集群本身（FR-07.1）
#   - 幂等：已装则跳过
#   - 统一使用配置中的镜像仓库与代理
# =============================================================================

if [ -n "${__DK_COMPONENTS_SH:-}" ]; then return 0; fi
__DK_COMPONENTS_SH=1

# 组件清单目录
COMPONENT_DIR="${DK_MANIFEST_DIR}/components"

# 记录各组件安装结果，供报告使用
declare -gA COMPONENT_STATUS=()

# =============================================================================
# 入口
# =============================================================================
components_install_all() {
    local node="${1:-local}"
    local failed=0

    if [ "${CFG[with_metrics]}" = "1" ]; then
        _component_install "metrics-server" "$node" || failed=$((failed + 1))
    fi

    if [ "${CFG[with_dashboard]}" = "1" ]; then
        _component_install "prometheus" "$node" || failed=$((failed + 1))
        _component_install "grafana" "$node" || failed=$((failed + 1))
    fi

    if [ "${CFG[with_logs]}" = "1" ]; then
        _component_install "loki" "$node" || failed=$((failed + 1))
        _component_install "promtail" "$node" || failed=$((failed + 1))
    fi

    # 汇总
    if [ ${#COMPONENT_STATUS[@]} -gt 0 ]; then
        log_info ""
        log_info "${C_BOLD}可选组件安装结果${C_RESET}"
        local k
        for k in "${!COMPONENT_STATUS[@]}"; do
            if [ "${COMPONENT_STATUS[$k]}" = "成功" ]; then
                log_ok "  ${k}: ${COMPONENT_STATUS[$k]}"
            else
                log_warn "  ${k}: ${COMPONENT_STATUS[$k]}"
            fi
        done
    fi

    # 需求 FR-07.1：失败隔离，只告警不中断
    if [ "$failed" -gt 0 ]; then
        log_warn "${failed} 个可选组件安装失败，集群本身不受影响"
        log_info "  可在报告中查看失败原因，或稍后重试: ./deploy.sh install --with-metrics"
        return 1
    fi
    return 0
}

# =============================================================================
# 单组件安装
# =============================================================================
_component_install() {
    local name="$1" node="${2:-local}"
    local manifest="${COMPONENT_DIR}/${name}"

    # 已安装检查
    if _component_installed "$name"; then
        log_info "${name} 已安装，跳过"
        COMPONENT_STATUS[$name]="已存在"
        return 0
    fi

    if [ ! -e "$manifest" ]; then
        log_warn "${name} 清单不存在: ${manifest}"
        COMPONENT_STATUS[$name]="清单缺失"
        return 1
    fi

    log_info "安装 ${name}..."

    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] 将应用 ${manifest}"
        COMPONENT_STATUS[$name]="dry-run"
        return 0
    fi

    local out
    out="$(kube apply -f "$manifest" 2>&1)"
    if [ $? -ne 0 ]; then
        log_error "${name} 安装失败:"
        printf '%s\n' "$out" | while IFS= read -r l; do log_error "  $l"; done
        COMPONENT_STATUS[$name]="失败"
        return 1
    fi

    # 等待就绪（有限时间，不阻塞主流程）
    _component_wait "$name" 180

    COMPONENT_STATUS[$name]="成功"
    log_ok "${name} 安装完成"
    return 0
}

_component_installed() {
    local name="$1"
    case "$name" in
        metrics-server)
            kube get deploy metrics-server -n kube-system >/dev/null 2>&1
            ;;
        prometheus|grafana)
            kube get deploy -n monitoring >/dev/null 2>&1
            ;;
        loki|promtail)
            kube get ds -n logging >/dev/null 2>&1
            ;;
        *) return 1 ;;
    esac
}

_component_wait() {
    local name="$1" timeout="${2:-180}"
    local ns="" selector=""
    case "$name" in
        metrics-server) ns="kube-system"; selector="k8s-app=metrics-server" ;;
        prometheus)     ns="monitoring";  selector="app=prometheus" ;;
        grafana)        ns="monitoring";  selector="app=grafana" ;;
        loki)           ns="logging";     selector="app=loki" ;;
        promtail)       ns="logging";     selector="app=promtail" ;;
        *) return 0 ;;
    esac

    local elapsed=0
    while [ $elapsed -lt "$timeout" ]; do
        if kube wait --for=condition=available "deploy" -n "$ns" -l "$selector" --timeout=5s >/dev/null 2>&1; then
            return 0
        fi
        # DaemonSet 用不同判断
        if [ "$name" = "promtail" ] || [ "$name" = "loki" ]; then
            local ready
            ready="$(kube get pods -n "$ns" -l "$selector" --no-headers 2>/dev/null | grep -c Running || true)"
            [ "${ready:-0}" -gt 0 ] && return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    log_warn "${name} 未在 ${timeout}s 内就绪，请稍后检查"
    return 0   # 不算失败，可能在拉镜像
}

# =============================================================================
# 卸载组件
# =============================================================================
components_uninstall() {
    local name="$1"
    case "$name" in
        dashboard)
            log_info "卸载监控看板"
            kube delete -f "${COMPONENT_DIR}/grafana" --ignore-not-found 2>/dev/null || true
            kube delete -f "${COMPONENT_DIR}/prometheus" --ignore-not-found 2>/dev/null || true
            ;;
        metrics)
            log_info "卸载指标采集"
            kube delete -f "${COMPONENT_DIR}/metrics-server" --ignore-not-found 2>/dev/null || true
            ;;
        logs)
            log_info "卸载日志采集"
            kube delete -f "${COMPONENT_DIR}/loki" --ignore-not-found 2>/dev/null || true
            kube delete -f "${COMPONENT_DIR}/promtail" --ignore-not-found 2>/dev/null || true
            ;;
        *)
            die "未知组件: ${name}（可选: dashboard / metrics / logs）"
            ;;
    esac
    log_ok "卸载完成"
}

# =============================================================================
# 组件状态
# =============================================================================
components_status() {
    log_info "${C_BOLD}可选组件状态${C_RESET}"
    local entries=(
        "metrics-server|kube-system|指标采集"
        "prometheus|monitoring|Prometheus"
        "grafana|monitoring|监控看板"
        "loki|logging|日志存储"
        "promtail|logging|日志采集"
    )
    local entry
    for entry in "${entries[@]}"; do
        local name="${entry%%|*}"
        local rest="${entry#*|}"
        local ns="${rest%%|*}"
        local label="${rest#*|}"
        local line
        line="$(kube get pods -n "$ns" --no-headers 2>/dev/null | grep "$name" | head -1)"
        if [ -n "$line" ]; then
            log_info "  ${label}: ${line}"
        else
            log_info "  ${label}: 未安装"
        fi
    done
}
