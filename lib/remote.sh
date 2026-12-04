
#!/usr/bin/env bash
# =============================================================================
# remote.sh - 远程执行抽象
#
# 单节点模式：node == "local"，直接本地执行
# 多节点模式：通过 SSH 分发
#
# 统一入口：remote_exec <node> <script>
#   node="local" 时直接 bash -c
#   其他值走 ssh
# =============================================================================

if [ -n "${__DK_REMOTE_SH:-}" ]; then return 0; fi
__DK_REMOTE_SH=1

# SSH 连接参数（从 CFG 读取，带默认值）
_ssh_opts() {
    local opts="-o BatchMode=no -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
    opts="$opts -o ConnectTimeout=10 -o ServerAliveInterval=10"
    [ -n "${CFG[ssh_key]:-}" ] && opts="$opts -i ${CFG[ssh_key]}"
    printf '%s' "$opts"
}

_ssh_target() {
    local node="$1"
    local user="${CFG[ssh_user]:-root}"
    local port="${CFG[ssh_port]:-22}"
    printf '%s@%s' "$user" "$node"
}

# remote_exec <node> <command...>
# 在指定节点执行命令。node="local" 时本地执行。
# 返回命令的退出码。
remote_exec() {
    local node="$1"; shift
    local cmd="$*"

    if [ "$node" = "local" ] || [ "$node" = "127.0.0.1" ] || [ "$node" = "$(hostname -I 2>/dev/null | awk '{print $1}')" ]; then
        log_debug "[local] ${cmd}"
        bash -c "$cmd"
        return $?
    fi

    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] [${node}] ${cmd}"
        return 0
    fi

    # shellcheck disable=SC2086
    ssh $(_ssh_opts) -p "${CFG[ssh_port]:-22}" "$(_ssh_target "$node")" "$cmd"
}

# remote_exec_capture <node> <command...>
# 执行并捕获输出到 RET
remote_exec_capture() {
    local node="$1"; shift
    local cmd="$*"

    if [ "$node" = "local" ] || [ "$node" = "127.0.0.1" ]; then
        RET="$(bash -c "$cmd" 2>/dev/null)"
        return $?
    fi

    if [ "$DK_DRY_RUN" = "1" ]; then
        RET=""
        return 0
    fi

    # shellcheck disable=SC2086
    RET="$(ssh $(_ssh_opts) -p "${CFG[ssh_port]:-22}" "$(_ssh_target "$node")" "$cmd" 2>/dev/null)"
    return $?
}

# remote_copy <node> <src> <dst>
remote_copy() {
    local node="$1" src="$2" dst="$3"
    if [ "$node" = "local" ]; then
        cp -f "$src" "$dst"
        return $?
    fi
    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] [${node}] copy ${src} -> ${dst}"
        return 0
    fi
    # shellcheck disable=SC2086
    scp -q $(_ssh_opts) -P "${CFG[ssh_port]:-22}" "$src" "$(_ssh_target "$node"):${dst}"
}

# remote_upload_script <node>
# 把整个 deploy-k8s 目录打包上传到目标节点 /tmp/deploy-k8s-<pid>/
# 返回远端路径到 RET
remote_upload_script() {
    local node="$1"
    if [ "$node" = "local" ]; then
        RET="$DK_ROOT"
        return 0
    fi

    local remote_dir="/tmp/deploy-k8s-$$"
    local tarball
    tarball="$(mktemp -t dk-XXXXXX.tar.gz)"

    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] [${node}] 将上传脚本到 ${remote_dir}"
        rm -f "$tarball"
        RET="$remote_dir"
        return 0
    fi

    log_debug "打包脚本..."
    tar -czf "$tarball" -C "$(dirname "$DK_ROOT")" "$(basename "$DK_ROOT")" 2>/dev/null

    log_debug "上传到 ${node}..."
    remote_exec "$node" "mkdir -p ${remote_dir}" || { rm -f "$tarball"; return 1; }
    # shellcheck disable=SC2086
    scp -q $(_ssh_opts) -P "${CFG[ssh_port]:-22}" "$tarball" \
        "$(_ssh_target "$node"):${remote_dir}.tar.gz" || { rm -f "$tarball"; return 1; }

    remote_exec "$node" "tar -xzf ${remote_dir}.tar.gz -C ${remote_dir} --strip-components=1 && rm -f ${remote_dir}.tar.gz" \
        || { rm -f "$tarball"; return 1; }

    rm -f "$tarball"
    RET="$remote_dir"
    return 0
}

# remote_test <node>
# 测试连通性与权限。返回 0 表示可远程执行。
remote_test() {
    local node="$1"
    if [ "$node" = "local" ]; then
        return 0
    fi
    if [ "$DK_DRY_RUN" = "1" ]; then
        return 0
    fi
    remote_exec_capture "$node" "id -u" >/dev/null 2>&1 || {
        log_error "[${node}] SSH 连接失败"
        return 1
    }
    if [ "$RET" != "0" ]; then
        log_warn "[${node}] 非 root 用户，将尝试 sudo"
        remote_exec_capture "$node" "sudo -n true" >/dev/null 2>&1 || {
            log_error "[${node}] 无法获得 root 权限"
            return 1
        }
    fi
    return 0
}

# 判断当前节点是否为 local
is_local_node() {
    local node="$1"
    [ "$node" = "local" ] && return 0
    local myip
    myip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    [ -n "$myip" ] && [ "$node" = "$myip" ]
}
