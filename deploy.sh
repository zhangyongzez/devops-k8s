#!/usr/bin/env bash
# =============================================================================
# deploy.sh - K8s / K3s 一键部署脚本 主入口
#
# 用法：./deploy.sh <子命令> [选项]
# 帮助：./deploy.sh help
# =============================================================================

set -o pipefail

# 解析脚本真实路径（支持软链接调用）
_SELF="${BASH_SOURCE[0]}"
while [ -L "$_SELF" ]; do
    _DIR="$(cd -P "$(dirname "$_SELF")" && pwd)"
    _SELF="$(readlink "$_SELF")"
    [[ "$_SELF" != /* ]] && _SELF="${_DIR}/${_SELF}"
done
DK_ROOT="$(cd -P "$(dirname "$_SELF")" && pwd)"
export DK_ROOT

# shellcheck source=lib/common.sh
source "${DK_ROOT}/lib/common.sh"
# shellcheck source=lib/yaml.sh
source "${DK_ROOT}/lib/yaml.sh"
# shellcheck source=lib/config.sh
source "${DK_ROOT}/lib/config.sh"
# shellcheck source=lib/options.sh
source "${DK_ROOT}/lib/options.sh"
# shellcheck source=lib/precheck.sh
source "${DK_ROOT}/lib/precheck.sh"

# 可选加载（后续阶段实现，缺失时不影响已有功能）
for _m in remote runtime install join ops app components; do
    if [ -f "${DK_ROOT}/lib/${_m}.sh" ]; then
        # shellcheck disable=SC1090
        source "${DK_ROOT}/lib/${_m}.sh"
    fi
done

# =============================================================================
# 帮助
# =============================================================================
usage() {
    cat <<EOF
${C_BOLD}K8s / K3s 一键部署脚本 v${DK_SCRIPT_VERSION}${C_RESET}

${C_BOLD}用法${C_RESET}
  ./deploy.sh <子命令> [选项]

${C_BOLD}子命令${C_RESET}
  precheck      仅执行环境检查
  install       部署集群（单节点 / 多节点）
  join          分段模式：agent 节点加入集群
  scale         追加或下线节点
  status        查看集群与节点状态
  uninstall     卸载集群或指定节点
  app           应用部署 / 回滚 / 状态
  backup        集群数据备份
  restore       从快照恢复
  doctor        部署后健康诊断
  kubeconfig    导出 kubeconfig
  logs          导出日志包
  help          显示帮助

${C_BOLD}常用示例${C_RESET}
  # 1. 单节点开发测试（5 分钟起一套）
  ./deploy.sh install --mode single --engine k3s

  # 2. 三节点一键部署
  ./deploy.sh install --mode multi -c config/cluster.yaml

  # 3. 内网离线分段部署（server 端）
  ./deploy.sh install --mode single --offline --role server

  # 4. 分段部署（agent 端，粘贴 server 输出的命令）
  ./deploy.sh join --server https://10.0.0.1:6443 --token K10xxx

  # 5. 预演（不实际变更）
  ./deploy.sh install --mode single --dry-run

${C_BOLD}核心选项${C_RESET}
  --mode single|multi         部署模式（默认 single）
  --execute oneshot|segment   执行方式（默认 oneshot）
  --engine k3s|kubeadm        部署引擎（默认 k3s）
  --role server|agent         节点角色（默认 server）
  --config, -c <file>         配置文件
  --node-ip <ip>              本节点集群通信 IP
  --pod-cidr <cidr>           Pod 网段
  --service-cidr <cidr>       Service 网段
  --offline / --no-offline    离线模式（默认开启）
  --with-metrics              安装指标采集
  --with-dashboard            安装监控看板
  --with-logs                 安装日志采集
  --dry-run                   只打印变更，不执行
  --yes, -y                   跳过普通确认
  --log-level error|warn|info|debug

${C_BOLD}更多参数${C_RESET}
  ./deploy.sh help --all       显示全部选项
  ./deploy.sh help <子命令>    显示子命令详情
  docs/params.md               参数手册
EOF
}

usage_all() {
    cat <<EOF
${C_BOLD}全部选项${C_RESET}

${C_BOLD}基础与角色${C_RESET}
  --mode <single|multi>        部署模式
  --execute <oneshot|segment>  一键执行 / 分段执行
  --engine <k3s|kubeadm>       部署引擎
  --role <server|agent>        节点角色
  --cluster-name <name>        集群名称
  --version <ver>              集群版本
  --node-ip <ip>               本节点集群通信 IP
  --api-port <port>            API 端口（默认 6443）
  --data-dir <path>            数据目录
  --config, -c <file>          配置文件
  --profile <name>             使用预置模板

${C_BOLD}网络${C_RESET}
  --pod-cidr <cidr>            Pod 网段
  --service-cidr <cidr>        Service 网段
  --cluster-dns <ip>           集群 DNS 地址
  --cni <name>                 网络插件（flannel|calico|canal）
  --mtu <n>                    MTU（跨 VPN 时下调）
  --http-proxy <url>           HTTP 代理
  --https-proxy <url>          HTTPS 代理
  --no-proxy <list>            不走代理的地址
  --registry-mirror <urls>     镜像加速地址
  --insecure-registry <list>   私有仓库地址
  --registry-auth <file>       仓库认证凭据

${C_BOLD}组件${C_RESET}
  --disable <list>             禁用组件
  --enable <list>              额外安装组件
  --storage-class <name>       默认存储类型
  --ingress / --no-ingress     是否安装入口控制器
  --with-metrics               安装指标采集
  --with-dashboard             安装监控看板
  --with-logs                  安装日志采集
  --with-audit                 开启审计日志
  --audit-log-days <n>         审计日志保留天数

${C_BOLD}安全${C_RESET}
  --token <token>              加入令牌（不指定则自动生成）
  --tls-san <list>             额外证书 SAN
  --kubeconfig-mode <mode>     kubeconfig 权限（默认 600）
  --kubeconfig-out <path>      kubeconfig 输出路径
  --disable-firewall-check     跳过防火墙检查
  --cert-rotate <days>         证书轮换提醒周期

${C_BOLD}离线${C_RESET}
  --offline                    启用离线模式（默认）
  --no-offline                 禁用离线模式
  --offline-dir <path>         离线包目录
  --offline-verify             校验离线包完整性
  --skip-image-pull-check      跳过镜像拉取预检

${C_BOLD}执行控制${C_RESET}
  --dry-run                    只打印，不执行
  --yes, -y                    跳过普通确认
  --force                      强制覆盖已有配置
  --resume                     从上次失败处继续
  --timeout <sec>              单步超时（默认 600）
  --parallel <n>               并发节点数（默认 1）
  --ssh-user <user>            SSH 用户
  --ssh-port <port>            SSH 端口
  --ssh-key <file>             SSH 私钥
  --ssh-password <pass>        SSH 密码
  --skip-precheck              跳过前置检查
  --log-level <level>          日志级别
  --report-dir <path>          报告输出目录
  --no-auto-rollback           部署失败不自动回滚
  --orchestrator-only          主控机仅编排，不作为节点

${C_BOLD}应用发布${C_RESET}
  --manifest <path>            应用清单
  --namespace, -n <ns>         命名空间
  --image <image>              镜像地址
  --tag <tag>                  镜像标签
  --replicas <n>               副本数
  --strategy <strategy>        发布策略
  --max-surge <n>              最大超出副本
  --max-unavailable <n>        最大不可用副本
  --wait-timeout <sec>         等待就绪超时
  --auto-rollback              失败自动回滚
  --record                     记录发布历史
EOF
}

# =============================================================================
# 子命令
# =============================================================================

cmd_precheck() {
    log_init precheck
    log_info "集群: ${CFG[cluster_name]}  模式: ${CFG[mode]}  引擎: ${CFG[engine]}"
    if [ "${CFG[dry_run]}" = "1" ]; then
        log_warn "dry-run 模式：precheck 只读，无副作用"
    fi
    precheck_run
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ "$DK_ASSUME_YES" = "1" ] || confirm "是否尝试自动修复可修复项？" "y"; then
            precheck_fix
        fi
    fi
    return $rc
}

cmd_install() {
    log_init install
    if ! declare -f install_main >/dev/null 2>&1; then
        die_with_hint "安装模块尚未就绪" "该子命令将在下一阶段实现"
    fi
    install_main "$@"
}

cmd_join() {
    log_init join
    if ! declare -f join_main >/dev/null 2>&1; then
        die_with_hint "join 模块尚未就绪" "该子命令将在下一阶段实现"
    fi
    join_main "$@"
}

cmd_status() {
    log_init status
    if ! declare -f status_main >/dev/null 2>&1; then
        die_with_hint "status 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    status_main "$@"
}

cmd_uninstall() {
    log_init uninstall
    if ! declare -f uninstall_main >/dev/null 2>&1; then
        die_with_hint "uninstall 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    uninstall_main "$@"
}

cmd_scale() {
    log_init scale
    if ! declare -f scale_main >/dev/null 2>&1; then
        die_with_hint "scale 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    scale_main "$@"
}

cmd_doctor() {
    log_init doctor
    if ! declare -f doctor_main >/dev/null 2>&1; then
        die_with_hint "doctor 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    doctor_main "$@"
}

cmd_backup() {
    log_init backup
    if ! declare -f backup_main >/dev/null 2>&1; then
        die_with_hint "backup 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    backup_main "$@"
}

cmd_restore() {
    log_init restore
    if ! declare -f restore_main >/dev/null 2>&1; then
        die_with_hint "restore 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    restore_main "$@"
}

cmd_app() {
    log_init app
    if ! declare -f app_main >/dev/null 2>&1; then
        die_with_hint "app 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    # 第一个非选项参数是动作（deploy/rollback/...）
    local action="" args=()
    local a
    for a in "$@"; do
        case "$a" in
            deploy|rollback|status|history|pause|resume)
                if [ -z "$action" ]; then action="$a"; else args+=("$a"); fi
                ;;
            *) args+=("$a") ;;
        esac
    done
    app_main "$action" "${args[@]}"
}

cmd_kubeconfig() {
    log_init kubeconfig
    if ! declare -f kubeconfig_main >/dev/null 2>&1; then
        die_with_hint "kubeconfig 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    kubeconfig_main "$@"
}

cmd_logs() {
    log_init logs
    if ! declare -f logs_main >/dev/null 2>&1; then
        die_with_hint "logs 模块尚未就绪" "该子命令将在后续阶段实现"
    fi
    logs_main "$@"
}

# =============================================================================
# 主流程
# =============================================================================
main() {
    local subcmd="${1:-help}"
    [ $# -gt 0 ] && shift

    # help 不需要初始化配置
    case "$subcmd" in
        help|--help|-h)
            if [ "${1:-}" = "--all" ]; then usage_all; else usage; fi
            exit 0
            ;;
        --version|-v)
            echo "deploy-k8s v${DK_SCRIPT_VERSION}"
            exit 0
            ;;
    esac

    # 1. 默认值
    config_set_defaults

    # 2. 预置模板（--profile）
    local _args=("$@")
    local _i=0 _profile=""
    while [ $_i -lt ${#_args[@]} ]; do
        case "${_args[$_i]}" in
            --profile) _i=$((_i+1)); _profile="${_args[$_i]:-}" ;;
            --profile=*) _profile="${_args[$_i]#*=}" ;;
        esac
        _i=$((_i+1))
    done
    if [ -n "$_profile" ]; then
        local pf="${DK_CONFIG_DIR}/profile/${_profile}.yaml"
        [ -f "$pf" ] || die_with_hint "模板不存在: ${pf}" "可用模板: $(ls "${DK_CONFIG_DIR}/profile/" 2>/dev/null | tr '\n' ' ')"
        config_load_file "$pf"
    fi

    # 3. 配置文件（--config）
    local _cfg=""
    _i=0
    while [ $_i -lt ${#_args[@]} ]; do
        case "${_args[$_i]}" in
            --config|-c) _i=$((_i+1)); _cfg="${_args[$_i]:-}" ;;
            --config=*) _cfg="${_args[$_i]#*=}" ;;
        esac
        _i=$((_i+1))
    done
    if [ -n "$_cfg" ]; then
        config_load_file "$_cfg" || die "配置文件加载失败: $_cfg"
    elif [ -f "${DK_CONFIG_DIR}/cluster.yaml" ]; then
        # 默认配置（存在则加载）
        config_load_file "${DK_CONFIG_DIR}/cluster.yaml" 2>/dev/null || true
    fi

    # 4. 环境变量
    config_apply_env

    # 5. 命令行（最高优先级）
    parse_options "$@" || exit $DK_EXIT_USAGE

    # 6. 同步到全局
    config_apply_globals

    # 7. 规范化布尔值与引擎默认值
    config_normalize
    config_apply_engine_defaults

    # 8. 校验
    config_validate || die "配置校验失败，请检查上述错误" "$DK_EXIT_USAGE"

    # 8. 生效配置落盘
    mkdir -p "$DK_REPORT_DIR" 2>/dev/null
    config_dump_effective "${DK_REPORT_DIR}/effective-config.yaml" 2>/dev/null

    # 9. 分发子命令
    case "$subcmd" in
        precheck)   cmd_precheck "$@" ;;
        install)    cmd_install "$@" ;;
        join)       cmd_join "$@" ;;
        status)     cmd_status "$@" ;;
        uninstall)  cmd_uninstall "$@" ;;
        scale)      cmd_scale "$@" ;;
        doctor)     cmd_doctor "$@" ;;
        backup)     cmd_backup "$@" ;;
        restore)    cmd_restore "$@" ;;
        app)        cmd_app "$@" ;;
        kubeconfig) cmd_kubeconfig "$@" ;;
        logs)       cmd_logs "$@" ;;
        *)
            log_error "未知子命令: $subcmd"
            echo "" >&2
            usage >&2
            exit $DK_EXIT_USAGE
            ;;
    esac
}

main "$@"
exit $?
