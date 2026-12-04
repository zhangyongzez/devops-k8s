
#!/usr/bin/env bash
# =============================================================================
# options.sh - 命令行参数解析
#
# 所有选项同时支持命令行与配置文件，命令行优先（需求 FR-03）
# =============================================================================

if [ -n "${__DK_OPTIONS_SH:-}" ]; then return 0; fi
__DK_OPTIONS_SH=1

# 全局：记录哪些键被命令行显式设置过（用于优先级判断）
declare -gA CLI_SET=()

# _opt <key> <value>
_opt() {
    CFG[$1]="$2"
    CLI_SET[$1]=1
}

# 需要参数的选项映射：--xxx -> CFG key
# 值 "1" 表示该选项是布尔开关（不需要值）
_opt_key() {
    case "$1" in
        # 基础与角色
        --mode)              echo mode ;;
        --execute)           echo execute ;;
        --role)              echo role ;;
        --engine)            echo engine ;;
        --cluster-name)      echo cluster_name ;;
        --version)           echo version ;;
        --node-ip)           echo node_ip ;;
        --api-port)          echo api_port ;;
        --data-dir)          echo data_dir ;;
        --config|-c)         echo config_file ;;
        --profile)           echo profile ;;

        # 网络
        --pod-cidr)          echo pod_cidr ;;
        --service-cidr)      echo service_cidr ;;
        --cluster-dns)       echo cluster_dns ;;
        --cni)               echo cni ;;
        --mtu)               echo mtu ;;
        --http-proxy)        echo http_proxy ;;
        --https-proxy)       echo https_proxy ;;
        --no-proxy)          echo no_proxy ;;
        --registry-mirror)   echo registry_mirror ;;
        --insecure-registry) echo insecure_registry ;;
        --registry-auth)     echo registry_auth ;;

        # 组件
        --disable)           echo disable_components ;;
        --enable)            echo enable_components ;;
        --storage-class)     echo storage_class ;;
        --ingress)           echo ingress ;;
        --no-ingress)        echo __no_ingress ;;
        --with-metrics)      echo with_metrics ;;
        --with-dashboard)    echo with_dashboard ;;
        --with-logs)         echo with_logs ;;
        --with-audit)        echo with_audit ;;
        --audit-log-days)    echo audit_log_days ;;

        # 安全
        --token)             echo token ;;
        --tls-san)           echo tls_san ;;
        --kubeconfig-mode)   echo kubeconfig_mode ;;
        --kubeconfig-out)    echo kubeconfig_out ;;
        --disable-firewall-check) echo disable_firewall_check ;;
        --cert-rotate)       echo cert_rotate ;;

        # 离线
        --offline)           echo offline ;;
        --no-offline)        echo __no_offline ;;
        --offline-dir)       echo offline_dir ;;
        --offline-verify)    echo offline_verify ;;
        --skip-image-pull-check) echo skip_image_pull_check ;;

        # 执行控制
        --dry-run)           echo dry_run ;;
        --yes|-y)            echo assume_yes ;;
        --force)             echo force ;;
        --resume)            echo resume ;;
        --timeout)           echo timeout ;;
        --parallel)          echo parallel ;;
        --ssh-user)          echo ssh_user ;;
        --ssh-port)          echo ssh_port ;;
        --ssh-key)           echo ssh_key ;;
        --ssh-password)      echo ssh_password ;;
        --server)            echo join_server ;;
        --keep-data)         echo keep_data ;;
        --add)               echo scale_add ;;
        --remove)            echo scale_remove ;;
        --drain-only)        echo scale_drain_only ;;
        --uninstall-node)    echo uninstall_node ;;
        --restore-from)      echo restore_from ;;
        --skip-precheck)     echo skip_precheck ;;
        --log-level)         echo log_level ;;
        --report-dir)        echo report_dir ;;
        --no-auto-rollback)  echo __no_auto_rollback ;;
        --orchestrator-only) echo orchestrator_only ;;
        --no-schedule-workload) echo no_schedule_workload ;;

        # 应用发布
        --manifest)          echo app_manifest ;;
        --namespace|-n)      echo app_namespace ;;
        --image)             echo app_image ;;
        --tag)               echo app_tag ;;
        --replicas)          echo app_replicas ;;
        --strategy)          echo app_strategy ;;
        --max-surge)         echo app_max_surge ;;
        --max-unavailable)   echo app_max_unavailable ;;
        --wait-timeout)      echo app_wait_timeout ;;
        --auto-rollback)     echo app_auto_rollback ;;
        --record)            echo app_record ;;
        --to)                echo app_rollback_to ;;
        --app)               echo app_name ;;

        *)                   echo "" ;;
    esac
}

# 布尔开关（不需要值，出现即为 1）
_is_boolean() {
    case "$1" in
        --ingress|--no-ingress|--with-metrics|--with-dashboard|--with-logs|--with-audit|\
        --offline|--no-offline|--offline-verify|--dry-run|--yes|-y|--force|--resume|--skip-precheck|\
        --disable-firewall-check|--skip-image-pull-check|--no-auto-rollback|--auto-rollback|\
        --orchestrator-only|--no-schedule-workload|--record|\
        --keep-data|--add|--remove|--drain-only)
            return 0 ;;
        *) return 1 ;;
    esac
}

# parse_options <args...>
# 解析命令行参数到 CFG。返回 0 成功，2 参数错误。
parse_options() {
    local errs=0
    while [ $# -gt 0 ]; do
        local arg="$1"
        case "$arg" in
            --*=*)
                # --key=value 形式
                local k="${arg%%=*}" v="${arg#*=}"
                local key; key="$(_opt_key "$k")"
                if [ -z "$key" ]; then
                    log_error "未知选项: $k"; errs=$((errs+1)); shift; continue
                fi
                _opt "$key" "$v"
                shift
                ;;
            --*|-*)
                local key; key="$(_opt_key "$arg")"
                if [ -z "$key" ]; then
                    log_error "未知选项: $arg"
                    errs=$((errs+1)); shift; continue
                fi
                if _is_boolean "$arg"; then
                    _opt "$key" "1"
                    shift
                else
                    if [ $# -lt 2 ]; then
                        log_error "选项 $arg 需要一个值"; errs=$((errs+1)); shift; continue
                    fi
                    _opt "$key" "$2"
                    shift 2
                fi
                ;;
            *)
                # 位置参数（子命令等）由调用方处理
                shift
                ;;
        esac
    done

    # 后处理：布尔取反项
    if [ "${CFG[__no_ingress]:-}" = "1" ]; then CFG[ingress]="0"; fi
    if [ "${CFG[__no_auto_rollback]:-}" = "1" ]; then CFG[auto_rollback]="0"; fi
    if [ "${CFG[__no_offline]:-}" = "1" ]; then CFG[offline]="0"; fi

    [ "$errs" -eq 0 ] || return 2
    return 0
}

# 把 CFG 同步到全局变量（供其他库使用）
config_apply_globals() {
    DK_DRY_RUN="${CFG[dry_run]}"
    DK_ASSUME_YES="${CFG[assume_yes]}"
    case "${CFG[log_level]}" in
        error) DK_LOG_LEVEL=0 ;;
        warn)  DK_LOG_LEVEL=1 ;;
        info)  DK_LOG_LEVEL=2 ;;
        debug) DK_LOG_LEVEL=3 ;;
    esac
    if [ -n "${CFG[report_dir]}" ]; then
        DK_REPORT_DIR="${CFG[report_dir]}"
    fi
    if [ -n "${CFG[token]}" ]; then
        secret_register "${CFG[token]}"
    fi
    if [ -n "${CFG[ssh_password]}" ]; then
        secret_register "${CFG[ssh_password]}"
    fi
    return 0
}
