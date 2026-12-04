#!/usr/bin/env bash
# =============================================================================
# config.sh - 配置体系
#
# 优先级（高 → 低），需求 FR-03.8：
#   命令行参数 > 环境变量 > 配置文件 > 预置模板 > 脚本默认值
#
# 最终生效配置写入 reports/effective-config.yaml
# =============================================================================

if [ -n "${__DK_CONFIG_SH:-}" ]; then return 0; fi
__DK_CONFIG_SH=1

# 需要 source yaml.sh
if [ -z "${__DK_YAML_SH:-}" ]; then
    # shellcheck source=lib/yaml.sh
    source "${DK_LIB_DIR}/yaml.sh"
fi

# =============================================================================
# 默认值
# =============================================================================
declare -gA CFG 2>/dev/null || true

config_set_defaults() {
    # ---- 基础与角色 ----
    CFG[mode]="single"
    CFG[execute]="oneshot"
    CFG[role]="server"
    CFG[cluster_name]="k8s-cluster"
    CFG[version]=""                 # 空 = 按引擎取默认值
    CFG[engine]="k3s"                 # k3s | kubeadm
    CFG[node_ip]=""
    CFG[api_port]="6443"
    CFG[data_dir]="/var/lib/k8s"
    CFG[config_file]=""
    CFG[profile]=""

    # ---- 网络 ----
    CFG[pod_cidr]="10.42.0.0/16"
    CFG[service_cidr]="10.43.0.0/16"
    CFG[cluster_dns]="10.43.0.10"
    CFG[cni]="flannel"                # flannel | calico | canal
    CFG[mtu]=""
    CFG[http_proxy]=""
    CFG[https_proxy]=""
    CFG[no_proxy]=""
    CFG[registry_mirror]=""
    CFG[insecure_registry]=""
    CFG[registry_auth]=""

    # ---- 组件 ----
    CFG[disable_components]=""
    CFG[enable_components]=""
    CFG[storage_class]="local"
    CFG[ingress]="1"
    CFG[with_metrics]="0"
    CFG[with_dashboard]="0"
    CFG[with_logs]="0"
    CFG[with_audit]="0"
    CFG[audit_log_days]="30"

    # ---- 安全 ----
    CFG[token]=""
    CFG[tls_san]=""
    CFG[kubeconfig_mode]="600"
    CFG[kubeconfig_out]=""
    CFG[disable_firewall_check]="0"
    CFG[cert_rotate]=""

    # ---- 离线 ----
    CFG[offline]="1"                  # 离线优先
    CFG[offline_dir]="${DK_ROOT}/offline"
    CFG[offline_verify]="1"
    CFG[skip_image_pull_check]="0"

    # ---- 执行控制 ----
    CFG[dry_run]="0"
    CFG[assume_yes]="0"
    CFG[force]="0"
    CFG[resume]="0"
    CFG[timeout]="600"
    CFG[parallel]="1"
    CFG[skip_precheck]="0"
    CFG[log_level]="info"
    CFG[report_dir]=""
    CFG[auto_rollback]="1"            # 部署失败自动回滚
    CFG[orchestrator_only]="0"
    CFG[no_schedule_workload]="0"

    # ---- 分段模式 join ----
    CFG[join_server]=""
    CFG[join_token]=""

    # ---- 运维 ----
    CFG[keep_data]="0"
    CFG[scale_add]="0"
    CFG[scale_remove]="0"
    CFG[scale_drain_only]="0"
    CFG[scale_action]=""
    CFG[uninstall_node]=""
    CFG[restore_from]=""

    # ---- SSH ----
    CFG[ssh_user]="root"
    CFG[ssh_port]="22"
    CFG[ssh_key]=""
    CFG[ssh_password]=""

    # ---- 应用发布 ----
    CFG[app_manifest]=""
    CFG[app_namespace]="default"
    CFG[app_image]=""
    CFG[app_tag]=""
    CFG[app_replicas]=""
    CFG[app_strategy]="rolling"
    CFG[app_max_surge]="1"
    CFG[app_max_unavailable]="0"
    CFG[app_wait_timeout]="300"
    CFG[app_auto_rollback]="1"
    CFG[app_record]="1"
}

# 按引擎补默认版本（未显式指定时）
config_apply_engine_defaults() {
    if [ -z "${CFG[version]:-}" ]; then
        case "${CFG[engine]}" in
            k3s)     CFG[version]="v1.37.3+k3s1" ;;
            kubeadm) CFG[version]="v1.31.4" ;;
            *)       CFG[version]="v1.37.3+k3s1" ;;
        esac
    fi
    # k3s 版本带 +k3s 后缀，kubeadm 不带
    if [ "${CFG[engine]}" = "kubeadm" ]; then
        case "${CFG[version]}" in
            *+k3s*) CFG[version]="${CFG[version]%%+k3s*}" ;;
        esac
    fi
}

# =============================================================================
# 环境变量覆盖
# 支持 DK_<UPPER_NAME> 形式，例如 DK_MODE=multi
# =============================================================================
config_apply_env() {
    local k upper val
    for k in "${!CFG[@]}"; do
        upper="DK_$(printf '%s' "$k" | tr '[:lower:]' '[:upper:]')"
        if [ -n "${!upper:-}" ]; then
            CFG[$k]="${!upper}"
            log_debug "环境变量覆盖: $upper=${!upper}"
        fi
    done
}

# =============================================================================
# 配置文件加载
# =============================================================================

# 把扁平 YAML 映射到 CFG 键名
# YAML 路径 → CFG 键
_yaml_path_to_cfg() {
    case "$1" in
        cluster.name)              echo cluster_name ;;
        cluster.version)           echo version ;;
        cluster.mode)              echo mode ;;
        cluster.execute)           echo execute ;;
        cluster.engine)            echo engine ;;
        cluster.api_port)          echo api_port ;;
        cluster.data_dir)          echo data_dir ;;
        network.pod_cidr)          echo pod_cidr ;;
        network.service_cidr)      echo service_cidr ;;
        network.cluster_dns)       echo cluster_dns ;;
        network.cni)               echo cni ;;
        network.mtu)               echo mtu ;;
        network.http_proxy)        echo http_proxy ;;
        network.https_proxy)       echo https_proxy ;;
        network.no_proxy)          echo no_proxy ;;
        network.registry_mirror)   echo registry_mirror ;;
        network.insecure_registry) echo insecure_registry ;;
        network.registry_auth)     echo registry_auth ;;
        components.disable)        echo disable_components ;;
        components.enable)         echo enable_components ;;
        components.storage_class)  echo storage_class ;;
        components.ingress)        echo ingress ;;
        components.metrics)        echo with_metrics ;;
        components.dashboard)      echo with_dashboard ;;
        components.logs)           echo with_logs ;;
        components.audit_log_days) echo audit_log_days ;;
        offline.enabled)           echo offline ;;
        offline.dir)               echo offline_dir ;;
        app.manifest)              echo app_manifest ;;
        app.namespace)             echo app_namespace ;;
        app.strategy)              echo app_strategy ;;
        app.max_surge)             echo app_max_surge ;;
        app.max_unavailable)       echo app_max_unavailable ;;
        app.wait_timeout)          echo app_wait_timeout ;;
        app.auto_rollback)         echo app_auto_rollback ;;
        security.token)            echo token ;;
        security.tls_san)          echo tls_san ;;
        security.kubeconfig_mode)  echo kubeconfig_mode ;;
        *) echo "" ;;
    esac
}

# 把配置值规范化为 "1"/"0"
# YAML 中 true/false/yes/no/on/off 与 1/0 都接受
norm_bool() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        1|true|yes|on|y) printf '1' ;;
        *) printf '0' ;;
    esac
}

# 规范化所有布尔型配置项
config_normalize() {
    local keys=(
        offline offline_verify ingress with_metrics with_dashboard with_logs
        with_audit disable_firewall_check skip_image_pull_check dry_run
        assume_yes force resume skip_precheck auto_rollback orchestrator_only
        no_schedule_workload app_auto_rollback app_record keep_data
        scale_add scale_remove scale_drain_only
    )
    local k
    for k in "${keys[@]}"; do
        [ -n "${CFG[$k]:-}" ] && CFG[$k]="$(norm_bool "${CFG[$k]}")"
    done
}

# config_load_file <path>
config_load_file() {
    local f="$1"
    [ -f "$f" ] || { log_error "配置文件不存在: $f"; return 1; }

    local parsed
    parsed="$(mktemp)"
    if ! yaml_parse "$f" "$parsed"; then
        rm -f "$parsed"
        return 1
    fi
    yaml_load "$parsed"

    local key val cfgkey
    # 逐个映射已知键
    while IFS= read -r key; do
        [ -z "$key" ] && continue
        cfgkey="$(_yaml_path_to_cfg "$key")"
        if [ -z "$cfgkey" ]; then
            log_debug "配置文件中的未知键，忽略: $key"
            continue
        fi
        # 列表取长度>0 时拼成逗号分隔
        if [ "$(yaml_len "$key")" -gt 0 ]; then
            val="$(yaml_list "$key" | awk 'BEGIN{ORS=""} NR>1{printf ","} {printf "%s",$0}')"
        else
            val="$(yaml_get "$key" "")"
        fi
        CFG[$cfgkey]="$val"
    done < <(yaml_dump | cut -f1 | grep -v '__len' | sed 's/\[[0-9]*\]//g' | sort -u)

    # nodes 单独处理
    config_load_nodes "$f"

    rm -f "$parsed"
}

# 节点清单
declare -gA NODES 2>/dev/null || true
NODE_COUNT=0

config_load_nodes() {
    local f="$1"
    local parsed
    parsed="$(mktemp)"
    yaml_parse "$f" "$parsed" 2>/dev/null || { rm -f "$parsed"; return 0; }
    yaml_load "$parsed"

    local n
    n="$(yaml_len "nodes")"
    NODE_COUNT="$n"
    local i
    for ((i = 0; i < n; i++)); do
        NODES[$i.ip]="$(yaml_get "nodes[$i].ip")"
        NODES[$i.role]="$(yaml_get "nodes[$i].role" "agent")"
        NODES[$i.ssh_port]="$(yaml_get "nodes[$i].ssh_port" "22")"
        NODES[$i.ssh_user]="$(yaml_get "nodes[$i].ssh_user" "root")"
        NODES[$i.labels]="$(yaml_get "nodes[$i].labels" "")"
    done
    rm -f "$parsed"
}

# =============================================================================
# 校验
# =============================================================================
config_validate() {
    local errs=0

    case "${CFG[mode]}" in
        single|multi) ;;
        *) log_error "mode 取值无效: ${CFG[mode]}（应为 single 或 multi）"; errs=$((errs+1)) ;;
    esac
    case "${CFG[execute]}" in
        oneshot|segment) ;;
        *) log_error "execute 取值无效: ${CFG[execute]}（应为 oneshot 或 segment）"; errs=$((errs+1)) ;;
    esac
    case "${CFG[role]}" in
        server|agent) ;;
        *) log_error "role 取值无效: ${CFG[role]}（应为 server 或 agent）"; errs=$((errs+1)) ;;
    esac
    case "${CFG[engine]}" in
        k3s|kubeadm) ;;
        *) log_error "engine 取值无效: ${CFG[engine]}（应为 k3s 或 kubeadm）"; errs=$((errs+1)) ;;
    esac

    if ! is_cidr "${CFG[pod_cidr]}"; then
        log_error "pod_cidr 格式无效: ${CFG[pod_cidr]}"
        errs=$((errs+1))
    fi
    if ! is_cidr "${CFG[service_cidr]}"; then
        log_error "service_cidr 格式无效: ${CFG[service_cidr]}"
        errs=$((errs+1))
    fi
    if cidr_overlap "${CFG[pod_cidr]}" "${CFG[service_cidr]}" 2>/dev/null; then
        log_error "pod_cidr (${CFG[pod_cidr]}) 与 service_cidr (${CFG[service_cidr]}) 重叠"
        errs=$((errs+1))
    fi

    if [ -n "${CFG[api_port]}" ] && ! [[ "${CFG[api_port]}" =~ ^[0-9]+$ ]]; then
        log_error "api_port 必须是数字: ${CFG[api_port]}"
        errs=$((errs+1))
    fi

    [ "$errs" -eq 0 ] && return 0
    return 1
}

# =============================================================================
# 输出生效配置
# =============================================================================
config_dump_effective() {
    local out="$1"
    mkdir -p "$(dirname "$out")" 2>/dev/null || true
    {
        echo "# 生效配置 - 生成于 $(date '+%Y-%m-%d %H:%M:%S')"
        echo "# 优先级：命令行 > 环境变量 > 配置文件 > 模板 > 默认值"
        echo ""
        echo "cluster:"
        echo "  name: ${CFG[cluster_name]}"
        echo "  version: ${CFG[version]}"
        echo "  engine: ${CFG[engine]}"
        echo "  mode: ${CFG[mode]}"
        echo "  execute: ${CFG[execute]}"
        echo "  role: ${CFG[role]}"
        echo "  api_port: ${CFG[api_port]}"
        echo "  data_dir: ${CFG[data_dir]}"
        echo "  node_ip: ${CFG[node_ip]:-（自动探测）}"
        echo ""
        echo "network:"
        echo "  pod_cidr: ${CFG[pod_cidr]}"
        echo "  service_cidr: ${CFG[service_cidr]}"
        echo "  cluster_dns: ${CFG[cluster_dns]}"
        echo "  cni: ${CFG[cni]}"
        echo "  mtu: ${CFG[mtu]:-自动}"
        echo "  registry_mirror: ${CFG[registry_mirror]:-无}"
        echo "  insecure_registry: ${CFG[insecure_registry]:-无}"
        echo "  http_proxy: $( [ -n "${CFG[http_proxy]}" ] && echo '已配置' || echo '无')"
        echo ""
        echo "components:"
        echo "  disable: ${CFG[disable_components]:-无}"
        echo "  storage_class: ${CFG[storage_class]}"
        echo "  ingress: ${CFG[ingress]}"
        echo "  metrics: ${CFG[with_metrics]}"
        echo "  dashboard: ${CFG[with_dashboard]}"
        echo "  logs: ${CFG[with_logs]}"
        echo "  audit_log_days: ${CFG[audit_log_days]}"
        echo ""
        echo "offline:"
        echo "  enabled: ${CFG[offline]}"
        echo "  dir: ${CFG[offline_dir]}"
        echo ""
        echo "execution:"
        echo "  dry_run: ${CFG[dry_run]}"
        echo "  parallel: ${CFG[parallel]}"
        echo "  timeout: ${CFG[timeout]}"
        echo "  skip_precheck: ${CFG[skip_precheck]}"
        echo "  log_level: ${CFG[log_level]}"
        echo ""
        if [ "$NODE_COUNT" -gt 0 ]; then
            echo "nodes:"
            local i
            for ((i = 0; i < NODE_COUNT; i++)); do
                echo "  - ip: ${NODES[$i.ip]}"
                echo "    role: ${NODES[$i.role]}"
                echo "    ssh_port: ${NODES[$i.ssh_port]}"
                echo "    ssh_user: ${NODES[$i.ssh_user]}"
            done
        fi
    } > "$out"
}

# 配置指纹：用于分段模式校验一致性（需求 FR-01-3）
config_fingerprint() {
    local parts=(
        "${CFG[engine]}"
        "${CFG[version]}"
        "${CFG[pod_cidr]}"
        "${CFG[service_cidr]}"
        "${CFG[cni]}"
        "${CFG[api_port]}"
        "${CFG[cluster_name]}"
    )
    local joined
    joined="$(printf '%s|' "${parts[@]}")"
    local h
    h="$(sha256_str "$joined")"
    printf '%s' "${h:0:16}"
}
