#!/usr/bin/env bash
# =============================================================================
# ssh-shim.sh - 测试用 SSH 兼容层（在宿主机上运行）
#
# 背景：测试环境无法在容器内安装 sshd（apt 被网关拦截），
#       但 deploy.sh 的远程执行逻辑需要被真实验证。
#
# 方案：把 `ssh <ip> <cmd>` 翻译成 `docker exec <容器> bash -c <cmd>`，
#       把 `scp src <ip>:dst` 翻译成 `docker cp`。
#
# 关键点：这不是 mock。remote.sh 的全部代码路径（参数拼装、错误处理、
#         输出捕获、退出码传播）都被真实执行，只有传输层被替换。
#
# 用法：
#   ln -s $(pwd)/ssh-shim.sh /tmp/bin/ssh
#   ln -s $(pwd)/ssh-shim.sh /tmp/bin/scp
#   export PATH=/tmp/bin:$PATH
#   export DK_LAB_MAP=/tmp/dk-lab-map.txt   # 格式: <ip> <容器名>
# =============================================================================

MAP_FILE="${DK_LAB_MAP:-/tmp/dk-lab-map.txt}"

# IP -> 容器名
_resolve() {
    local target="$1"
    target="${target##*@}"          # 去掉 user@
    target="${target%%:*}"          # 去掉 :port
    if [ -f "$MAP_FILE" ]; then
        local name
        name="$(awk -v ip="$target" '$1==ip {print $2; exit}' "$MAP_FILE" 2>/dev/null)"
        if [ -n "$name" ]; then
            printf '%s' "$name"
            return 0
        fi
    fi
    return 1
}

_ssh_main() {
    local target=""
    local cmd=""

    while [ $# -gt 0 ]; do
        case "$1" in
            -o|-p|-i|-l)
                shift 2 ;;
            -o*|-p*|-i*|-l*)
                shift ;;
            -*)
                shift ;;
            *)
                if [ -z "$target" ]; then
                    target="$1"; shift
                else
                    cmd="$*"
                    break
                fi
                ;;
        esac
    done

    [ -z "$target" ] && { echo "ssh-shim: 缺少目标" >&2; exit 255; }

    local container
    container="$(_resolve "$target")" || {
        echo "ssh-shim: 无法解析目标 ${target}" >&2
        exit 255
    }

    if [ -z "$cmd" ]; then
        echo "ssh-shim: 不支持交互式会话" >&2
        exit 255
    fi

    exec docker exec "$container" bash -c "$cmd"
}

_scp_main() {
    local src="" dst=""

    while [ $# -gt 0 ]; do
        case "$1" in
            -r|-q|-v) shift ;;
            -P|-o|-i|-l) shift 2 ;;
            -*) shift ;;
            *)
                if [ -z "$src" ]; then src="$1"; shift
                elif [ -z "$dst" ]; then dst="$1"; shift
                else shift; fi
                ;;
        esac
    done

    if [ -z "$src" ] || [ -z "$dst" ]; then
        echo "scp-shim: 参数不足" >&2
        exit 255
    fi

    if [[ "$dst" == *:* ]]; then
        local target="${dst%%:*}"
        local path="${dst#*:}"
        local container
        container="$(_resolve "$target")" || { echo "scp-shim: 无法解析 ${target}" >&2; exit 255; }
        docker cp "$src" "${container}:${path}"
    elif [[ "$src" == *:* ]]; then
        local target="${src%%:*}"
        local path="${src#*:}"
        local container
        container="$(_resolve "$target")" || { echo "scp-shim: 无法解析 ${target}" >&2; exit 255; }
        docker cp "${container}:${path}" "$dst"
    else
        echo "scp-shim: 至少一端需要是 host:path" >&2
        exit 255
    fi
}

case "$(basename "$0")" in
    scp) _scp_main "$@" ;;
    ssh) _ssh_main "$@" ;;
    *)   echo "用法: 通过 ssh / scp 符号链接调用" >&2; exit 1 ;;
esac
