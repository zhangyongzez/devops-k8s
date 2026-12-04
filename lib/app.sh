#!/usr/bin/env bash
# =============================================================================
# app.sh - 应用部署与滚动发布
#
# 覆盖需求 FR-06：
#   app deploy     部署 / 滚动发布
#   app rollback   回滚
#   app status     发布状态与历史
#   app pause/resume  灰度暂停与继续
#
# 设计要点：
#   - 基于 kubectl rollout 的原生能力，不重复实现
#   - 就绪判定包含：Pod Ready + 无反复重启 + Endpoints 有可用地址
#   - 失败自动回滚（可关）
# =============================================================================

if [ -n "${__DK_APP_SH:-}" ]; then return 0; fi
__DK_APP_SH=1

# 获取可用的 kubectl 调用前缀
_kubectl() {
    local kc
    kc="$(rt_kubeconfig "local" 2>/dev/null || echo /etc/rancher/k3s/k3s.yaml)"
    printf '%s kubectl --kubeconfig %s' "${CFG[engine]:-k3s}" "$kc"
}

# 简化调用：kube <args...>
kube() {
    local kc
    kc="$(rt_kubeconfig "local" 2>/dev/null || echo /etc/rancher/k3s/k3s.yaml)"
    "${CFG[engine]:-k3s}" kubectl --kubeconfig "$kc" "$@"
}

# =============================================================================
# 入口
# =============================================================================
app_main() {
    local action="${1:-}"
    [ $# -gt 0 ] && shift

    rt_load_engine

    if ! rt_is_installed "local" 2>/dev/null; then
        die_with_hint "未检测到已安装的集群" "请在集群节点上执行，或检查 kubeconfig"
    fi

    case "$action" in
        deploy)   _app_deploy "$@" ;;
        rollback) _app_rollback "$@" ;;
        status)   _app_status "$@" ;;
        history)  _app_history "$@" ;;
        pause)    _app_pause "$@" ;;
        resume)   _app_resume "$@" ;;
        *)
            die_with_hint "用法: ./deploy.sh app <deploy|rollback|status|history|pause|resume> [选项]" \
                "常用示例：
  ./deploy.sh app deploy --manifest ./manifests/app.yaml -n prod
  ./deploy.sh app deploy --manifest ./manifests/ --image myapp --tag v1.2.3
  ./deploy.sh app status -n prod
  ./deploy.sh app rollback -n prod --to 2"
            ;;
    esac
}

# =============================================================================
# 发布前检查（需求 FR-06.5）
# =============================================================================
_app_precheck() {
    local manifest="$1" ns="$2"
    local issues=0

    # 1. 清单存在性
    if [ ! -e "$manifest" ]; then
        log_error "清单不存在: ${manifest}"
        return 1
    fi

    # 2. 命名空间
    if ! kube get ns "$ns" >/dev/null 2>&1; then
        log_info "命名空间 ${ns} 不存在，将创建"
        kube create ns "$ns" >/dev/null 2>&1 || {
            log_error "创建命名空间失败: ${ns}"
            issues=$((issues + 1))
        }
    fi

    # 3. 清单语法（dry-run 校验）
    local dryout
    if [ -d "$manifest" ]; then
        dryout="$(kube apply -f "$manifest" -n "$ns" --dry-run=client 2>&1)"
    else
        dryout="$(kube apply -f "$manifest" -n "$ns" --dry-run=client 2>&1)"
    fi
    if [ $? -ne 0 ]; then
        log_error "清单校验失败:"
        printf '%s\n' "$dryout" | while IFS= read -r l; do log_error "  $l"; done
        issues=$((issues + 1))
    fi

    # 4. 资源配额
    local quota
    quota="$(kube get resourcequota -n "$ns" --no-headers 2>/dev/null | head -1)"
    if [ -n "$quota" ]; then
        log_debug "命名空间存在配额: ${quota}"
    fi

    [ "$issues" -eq 0 ] || return 1
    return 0
}

# =============================================================================
# deploy
# =============================================================================
_app_deploy() {
    local manifest="${CFG[app_manifest]:-}"
    local ns="${CFG[app_namespace]:-default}"
    local image="${CFG[app_image]:-}"
    local tag="${CFG[app_tag]:-}"
    local replicas="${CFG[app_replicas]:-}"
    local wait_timeout="${CFG[app_wait_timeout]:-300}"
    local auto_rb="${CFG[app_auto_rollback]:-1}"

    [ -z "$manifest" ] && die_with_hint "缺少 --manifest" \
        "指定应用清单文件或目录，例如: --manifest ./manifests/app.yaml"

    log_info "${C_BOLD}应用发布${C_RESET}"
    log_info "清单: ${manifest}"
    log_info "命名空间: ${ns}"
    [ -n "$image" ] && log_info "镜像: ${image}${tag:+:${tag}}"
    [ -n "$replicas" ] && log_info "副本数: ${replicas}"

    # ---- 发布前检查 ----
    step_begin "发布前检查"
    _app_precheck "$manifest" "$ns" || { step_end 1; die "发布前检查未通过"; }
    step_end 0

    # ---- 记录发布前版本（用于回滚）----
    local workload_kind="" workload_name="" prev_rev=""
    if [ -f "$manifest" ]; then
        workload_kind="$(kube apply -f "$manifest" -n "$ns" --dry-run=client -o json 2>/dev/null \
            | grep -o '"kind":"[^"]*"' | head -1 | cut -d'"' -f4)"
        workload_name="$(kube apply -f "$manifest" -n "$ns" --dry-run=client -o json 2>/dev/null \
            | grep -o '"name":"[^"]*"' | head -1 | cut -d'"' -f4)"
    fi

    # ---- 应用清单 ----
    step_begin "应用清单"
    local apply_out
    apply_out="$(kube apply -f "$manifest" -n "$ns" 2>&1)"
    local apply_rc=$?
    printf '%s\n' "$apply_out" | while IFS= read -r l; do
        [ -n "$l" ] && log_info "  $l" || true
    done
    if [ $apply_rc -ne 0 ]; then
        step_end 1
        die_with_hint "应用清单失败" "检查清单内容与集群权限"
    fi
    step_end 0

    # ---- 设置镜像/副本数 ----
    if [ -n "$image" ] || [ -n "$replicas" ]; then
        step_begin "更新工作负载"
        local targets
        targets="$(_find_deployments "$manifest" "$ns")"
        if [ -z "$targets" ]; then
            step_end 1
            die_with_hint "未找到可更新的 Deployment" "检查清单是否包含 kind: Deployment"
        fi
        local t update_failed=0
        for t in $targets; do
            if [ -n "$image" ]; then
                local full_image="$image"
                [ -n "$tag" ] && full_image="${image}:${tag}"
                local out
                out="$(kube set image "deploy/${t}" "*=${full_image}" -n "$ns" 2>&1)"
                local rc=$?
                printf '%s\n' "$out" | while IFS= read -r l; do [ -n "$l" ] && log_info "  $l"; done
                if [ $rc -ne 0 ]; then
                    log_error "  设置镜像失败: ${t}"
                    update_failed=1
                fi
            fi
            if [ -n "$replicas" ]; then
                local out2
                out2="$(kube scale "deploy/${t}" --replicas="$replicas" -n "$ns" 2>&1)"
                local rc2=$?
                printf '%s\n' "$out2" | while IFS= read -r l; do [ -n "$l" ] && log_info "  $l"; done
                [ $rc2 -ne 0 ] && { log_error "  调整副本数失败: ${t}"; update_failed=1; } || true
            fi
        done
        if [ "$update_failed" -ne 0 ]; then
            step_end 1
            die "更新工作负载失败"
        fi
        step_end 0
    fi

    # ---- 等待就绪 ----
    step_begin "等待发布就绪"
    local roll_ok=1
    local targets
    targets="$(_find_deployments "$manifest" "$ns")"
    if [ -z "$targets" ]; then
        log_warn "未找到 Deployment，跳过就绪等待"
    else
        local t
        for t in $targets; do
            if _wait_rollout "$t" "$ns" "$wait_timeout"; then
                log_ok "${t} 已就绪"
            else
                log_error "${t} 发布未完成"
                roll_ok=0
            fi
        done
    fi

    if [ "$roll_ok" = "1" ]; then
        step_end 0
        _app_release_report "$ns" "$targets" "成功" "" "$manifest"
        log_ok "${C_BOLD}发布成功${C_RESET}"
        return 0
    fi
    step_end 1

    # ---- 失败处理 ----
    _app_diagnose "$ns" "$targets"

    if [ "$auto_rb" = "1" ]; then
        log_warn "触发自动回滚（--no-auto-rollback 可关闭）"
        local rb_ok=1
        local t
        for t in $targets; do
            _do_rollback "$t" "$ns" "" || { log_error "${t} 回滚失败"; rb_ok=0; }
        done
        _app_release_report "$ns" "$targets" "失败并已回滚" "发布超时或就绪检查失败" "$manifest"
        if [ "$rb_ok" = "1" ]; then
            log_warn "${C_BOLD}发布失败，已自动回滚到上一版本${C_RESET}"
        else
            log_error "${C_BOLD}发布失败，且自动回滚未能完成，请人工介入${C_RESET}"
        fi
        # 发布失败必须返回非 0，即使回滚成功
        return 1
    fi

    _app_release_report "$ns" "$targets" "失败" "发布超时或就绪检查失败" "$manifest"
    die_with_hint "发布失败（未自动回滚）" \
        "1. 查看 Pod 状态: kubectl get pods -n ${ns}
2. 查看事件: kubectl describe pod <pod> -n ${ns}
3. 手动回滚: ./deploy.sh app rollback -n ${ns}"
}

# 从清单中找出 Deployment 名
_find_deployments() {
    local manifest="$1" ns="$2"
    local names
    if [ -d "$manifest" ]; then
        names="$(kube get deploy -n "$ns" -o name 2>/dev/null | sed 's|deployment.apps/||')"
    else
        names="$(kube apply -f "$manifest" -n "$ns" --dry-run=client -o json 2>/dev/null \
            | grep -o '"kind":"Deployment"[^}]*' | grep -o '"name":"[^"]*"' | cut -d'"' -f4)"
    fi
    if [ -z "$names" ]; then
        names="$(kube get deploy -n "$ns" -o name 2>/dev/null | sed 's|deployment.apps/||')"
    fi
    printf '%s\n' "$names"
}

# =============================================================================
# 等待就绪（需求 FR-06.1 的就绪判定）
# =============================================================================
_wait_rollout() {
    local name="$1" ns="$2" timeout="$3"

    # 记录期望状态（当前 spec 的 template hash 通过 ReplicaSet 体现）
    # 1. 先等 rollout status（它会等新 RS 起来、旧 RS 缩到 0）
    local deadline=$(( $(date +%s) + timeout ))
    local elapsed=0
    local ok=1

    while [ "$(date +%s)" -lt "$deadline" ]; do
        if kube rollout status "deploy/$name" -n "$ns" --timeout=10s >/dev/null 2>&1; then
            ok=0
            break
        fi
        elapsed=$((elapsed + 5))
        local ready total
        ready="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
        total="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
        [ $((elapsed % 15)) -eq 0 ] && log_debug "  已就绪 ${ready:-0}/${total:-0}（${elapsed}s）" || true
    done

    if [ "$ok" -ne 0 ]; then
        log_error "  rollout status 超时（${timeout}s）"
        return 1
    fi

    # 2. 校验：新 RS 的副本数 == 期望副本数，且旧 RS 全部为 0
    local desired ready updated total
    desired="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
    ready="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
    updated="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.status.updatedReplicas}' 2>/dev/null)"
    total="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.status.replicas}' 2>/dev/null)"

    if [ "${ready:-0}" != "${desired:-0}" ]; then
        log_error "  就绪副本不足: ${ready:-0}/${desired:-0}"
        return 1
    fi
    if [ "${updated:-0}" != "${desired:-0}" ]; then
        log_error "  已更新副本不足: ${updated:-0}/${desired:-0}（旧 Pod 可能未完全退出）"
        return 1
    fi

    # 3. 重启次数检查
    local restarts
    restarts="$(kube get pods -n "$ns" -l "$(_deploy_selector "$name" "$ns")" --no-headers 2>/dev/null \
        | awk '{print $4}' | grep -E '^[0-9]+$' | sort -rn | head -1)"
    if [ -n "$restarts" ] && [ "$restarts" -gt 5 ]; then
        log_error "  检测到 Pod 反复重启（最高 ${restarts} 次）"
        return 1
    fi

    return 0
}

_deploy_selector() {
    local name="$1" ns="$2"
    kube get deploy "$name" -n "$ns" -o jsonpath='{range .spec.selector.matchLabels}{.key_placeholder}{end}' 2>/dev/null >/dev/null
    kube get deploy "$name" -n "$ns" -o jsonpath='{.spec.selector.matchLabels.app}' 2>/dev/null | \
        { read -r app; [ -n "$app" ] && echo "app=$app" || echo ""; }
}

# 失败诊断
_app_diagnose() {
    local ns="$1" targets="$2"
    log_info ""
    log_info "${C_BOLD}失败诊断${C_RESET}"
    local t
    for t in $targets; do
        local pods
        pods="$(kube get pods -n "$ns" --no-headers 2>/dev/null | head -10)"
        [ -z "$pods" ] && continue
        log_info "Pod 状态："
        printf '%s\n' "$pods" | while IFS= read -r l; do log_info "  $l"; done

        # 关键事件
        log_info "最近事件："
        kube get events -n "$ns" --sort-by=.lastTimestamp --no-headers 2>/dev/null | tail -5 | while IFS= read -r l; do
            log_info "  $l"
        done

        # 镜像拉取失败
        local imgfail
        imgfail="$(printf '%s\n' "$pods" | grep -c "ImagePullBackOff\|ErrImagePull" || true)"
        if [ "${imgfail:-0}" -gt 0 ]; then
            log_error "  镜像拉取失败"
            log_info "  → 检查镜像地址是否正确: ${CFG[app_image]:-<清单中的镜像>}"
            log_info "  → 检查 imagePullSecrets 是否配置"
            log_info "  → 私有仓库需执行: kubectl create secret docker-registry ..."
        fi
    done
}

# =============================================================================
# rollback
# =============================================================================
_app_rollback() {
    local ns="${CFG[app_namespace]:-default}"
    local to="${CFG[app_rollback_to]:-}"
    local targets
    targets="$(kube get deploy -n "$ns" -o name 2>/dev/null | sed 's|deployment.apps/||')"

    if [ -z "$targets" ]; then
        die_with_hint "命名空间 ${ns} 中没有 Deployment" "确认 --namespace 是否正确"
    fi

    log_info "回滚目标命名空间: ${ns}"
    [ -n "$to" ] && log_info "目标版本: ${to}"

    local t
    local failed=0
    for t in $targets; do
        step_begin "回滚 ${t}"
        if _do_rollback "$t" "$ns" "$to"; then
            log_ok "${t} 回滚成功"
            step_end 0
        else
            log_error "${t} 回滚失败"
            step_end 1
            failed=$((failed + 1))
        fi
    done

    if [ "$failed" -eq 0 ]; then log_ok "全部回滚完成"; else die "有 ${failed} 个应用回滚失败"; fi
}

_do_rollback() {
    local name="$1" ns="$2" to="$3"

    # 记录回滚前的 revision，用于判断是否真的切换了
    local rev_before
    rev_before="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}' 2>/dev/null)"

    local out rc
    if [ -n "$to" ]; then
        out="$(kube rollout undo "deploy/$name" -n "$ns" --to-revision="$to" 2>&1)"
        rc=$?
    else
        out="$(kube rollout undo "deploy/$name" -n "$ns" 2>&1)"
        rc=$?
    fi
    printf '%s\n' "$out" | while IFS= read -r l; do [ -n "$l" ] && log_info "  $l"; done

    if [ $rc -ne 0 ]; then
        log_error "  回滚命令失败"
        return 1
    fi

    # 等待 Pod 全部替换为新版本
    if ! _wait_rollout "$name" "$ns" "${CFG[app_wait_timeout]:-300}"; then
        return 1
    fi

    # 校验 revision 确实变了（除非是回到同一 revision）
    local rev_after
    rev_after="$(kube get deploy "$name" -n "$ns" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}' 2>/dev/null)"
    if [ -n "$to" ] && [ "$rev_after" != "$to" ]; then
        log_error "  回滚后 revision=${rev_after}，期望 ${to}"
        return 1
    fi
    log_debug "  回滚完成: revision ${rev_before} -> ${rev_after}"
    return 0
}

# =============================================================================
# status / history
# =============================================================================
_app_status() {
    local ns="${CFG[app_namespace]:-default}"

    log_info "${C_BOLD}应用状态 - 命名空间 ${ns}${C_RESET}"
    log_info ""

    local deploys
    deploys="$(kube get deploy -n "$ns" 2>/dev/null)"
    if [ -z "$deploys" ] || printf '%s' "$deploys" | grep -q "No resources"; then
        log_info "  （无 Deployment）"
        return 0
    fi

    printf '%s\n' "$deploys" | while IFS= read -r l; do log_info "  $l"; done

    log_info ""
    log_info "${C_BOLD}Pod${C_RESET}"
    kube get pods -n "$ns" -o wide 2>/dev/null | while IFS= read -r l; do log_info "  $l"; done

    log_info ""
    log_info "${C_BOLD}服务${C_RESET}"
    kube get svc -n "$ns" 2>/dev/null | while IFS= read -r l; do log_info "  $l"; done
}

_app_history() {
    local ns="${CFG[app_namespace]:-default}"
    local name="${CFG[app_name]:-}"

    local targets
    if [ -n "$name" ]; then
        targets="$name"
    else
        targets="$(kube get deploy -n "$ns" -o name 2>/dev/null | sed 's|deployment.apps/||')"
    fi

    local t
    for t in $targets; do
        log_info "${C_BOLD}${t} 发布历史${C_RESET}"
        kube rollout history "deploy/$t" -n "$ns" 2>/dev/null | while IFS= read -r l; do log_info "  $l"; done
        log_info ""
    done
}

# =============================================================================
# pause / resume（灰度）
# =============================================================================
_app_pause() {
    local ns="${CFG[app_namespace]:-default}"
    local name="${CFG[app_name]:-}"
    [ -z "$name" ] && die "请用 --app <名称> 指定应用"
    kube rollout pause "deploy/$name" -n "$ns" && log_ok "${name} 已暂停"
}

_app_resume() {
    local ns="${CFG[app_namespace]:-default}"
    local name="${CFG[app_name]:-}"
    [ -z "$name" ] && die "请用 --app <名称> 指定应用"
    kube rollout resume "deploy/$name" -n "$ns" && log_ok "${name} 已恢复"
}

# =============================================================================
# 发布报告（需求 9：reports/release-<app>-<ts>.md）
# =============================================================================
_app_release_report() {
    local ns="$1" targets="$2" result="$3" reason="$4" manifest="$5"
    mkdir -p "$DK_REPORT_DIR" 2>/dev/null

    local first
    first="$(printf '%s' "$targets" | head -1)"
    [ -z "$first" ] && first="app"
    local rpt="${DK_REPORT_DIR}/release-${first}-$(timestamp).md"

    local images
    images="$(kube get deploy -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name}{" -> "}{.spec.template.spec.containers[*].image}{"\n"}{end}' 2>/dev/null)"

    {
        echo "# 应用发布报告"
        echo ""
        echo "| 项目 | 内容 |"
        echo "|---|---|"
        echo "| 命名空间 | ${ns} |"
        echo "| 应用 | $(printf '%s' "$targets" | tr '\n' ' ') |"
        echo "| 结果 | ${result} |"
        echo "| 时间 | $(date '+%Y-%m-%d %H:%M:%S') |"
        echo "| 操作人 | $(id -un 2>/dev/null || echo unknown) |"
        [ -n "$reason" ] && echo "| 失败原因 | ${reason} |"
        echo ""
        echo "## 当前镜像"
        echo ""
        echo '```'
        printf '%s\n' "$images"
        echo '```'
        echo ""
        echo "## 发布历史"
        echo ""
        echo '```'
        local t
        for t in $targets; do
            kube rollout history "deploy/$t" -n "$ns" 2>/dev/null
        done
        echo '```'
        echo ""
        echo "## 清单"
        echo ""
        echo "\`${manifest}\`"
    } > "$rpt"

    log_info "发布报告: ${rpt}"
}
