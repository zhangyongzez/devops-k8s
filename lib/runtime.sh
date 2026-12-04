#!/usr/bin/env bash
# =============================================================================
# runtime.sh - 运行时引擎统一分发层
#
# 根据 CFG[engine] 调用对应实现：
#   k3s     -> lib/runtime/k3s.sh
#   kubeadm -> lib/runtime/kubeadm.sh
#
# 上层只调用 rt_* 函数，不关心具体引擎
# =============================================================================

if [ -n "${__DK_RUNTIME_SH:-}" ]; then return 0; fi
__DK_RUNTIME_SH=1

rt_load_engine() {
    local engine="${CFG[engine]:-k3s}"
    local f="${DK_LIB_DIR}/runtime/${engine}.sh"
    if [ ! -f "$f" ]; then
        die_with_hint "不支持的引擎: ${engine}" \
            "可用引擎: k3s, kubeadm"
    fi
    # shellcheck disable=SC1090
    source "$f"
    log_debug "已加载引擎: ${engine}"
}

# 统一入口：转发到 rt_<engine>_<action>
_rt() {
    local action="$1"; shift
    local engine="${CFG[engine]:-k3s}"
    local fn="rt_${engine}_${action}"
    if ! declare -f "$fn" >/dev/null 2>&1; then
        die_with_hint "引擎 ${engine} 未实现 ${action}" "这可能是该引擎不支持的操作"
    fi
    "$fn" "$@"
}

rt_prepare()        { _rt prepare "$@"; }
rt_server_init()    { _rt server_init "$@"; }
rt_server_join()    { _rt server_join "$@"; }
rt_agent_join()     { _rt agent_join "$@"; }
rt_is_installed()   { _rt is_installed "$@"; }
rt_kubeconfig()     { _rt kubeconfig "$@"; }
rt_get_token()      { _rt get_token "$@"; }
rt_get_agent_token() { _rt get_agent_token "$@"; }
rt_kubectl()        { _rt kubectl "$@"; }
rt_wait_ready()     { _rt wait_ready "$@"; }
rt_service_stop()   { _rt service_stop "$@"; }
rt_service_start()  { _rt service_start "$@"; }
rt_uninstall()      { _rt uninstall "$@"; }
rt_backup()         { _rt backup "$@"; }
