#!/usr/bin/env bash
# =============================================================================
# common.sh - 基础库：常量、日志、错误处理、dry-run、脱敏、通用工具
# 所有其他库依赖本文件，必须最先 source
# =============================================================================

# ---- 防止重复 source ----
if [ -n "${__DK_COMMON_SH:-}" ]; then return 0; fi
__DK_COMMON_SH=1

# ---- 严格模式：未定义变量报错、管道错误传播 ----
# 注意：不用 set -e，因为我们要自行处理每一步的失败（需求 FR-05.2）
set -o pipefail
set -o errtrace

# =============================================================================
# 常量
# =============================================================================

# 脚本根目录（deploy-k8s/）
DK_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DK_LIB_DIR="${DK_ROOT}/lib"
DK_SCRIPT_DIR="${DK_ROOT}/scripts"
DK_CONFIG_DIR="${DK_ROOT}/config"
DK_MANIFEST_DIR="${DK_ROOT}/manifests"

DK_SCRIPT_VERSION="1.0.0"
DK_SCRIPT_NAME="$(basename "$0")"

# 运行时目录（可被 --report-dir 覆盖）
DK_LOG_DIR="${DK_ROOT}/logs"
DK_REPORT_DIR="${DK_ROOT}/reports"
DK_STATE_FILE="${DK_ROOT}/state.json"

# 退出码约定
readonly DK_EXIT_OK=0
readonly DK_EXIT_FAIL=1
readonly DK_EXIT_USAGE=2
readonly DK_EXIT_PRECHECK=3
readonly DK_EXIT_TIMEOUT=124
readonly DK_EXIT_INTERRUPT=130

# 终端颜色（非 TTY 或 NO_COLOR 时关闭）
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_CYAN=$'\033[36m'
else
    C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
fi

# =============================================================================
# 全局状态
# =============================================================================

# 配置关联数组（必须先声明，否则 CFG[x]=value 会被当作算术表达式求值）
declare -gA CFG
declare -gA NODES

# 日志级别：0=error 1=warn 2=info 3=debug
DK_LOG_LEVEL="${DK_LOG_LEVEL:-2}"
# 当前步骤名，用于日志前缀
DK_CURRENT_STEP=""
# 当前节点标识，用于多节点日志前缀
DK_CURRENT_NODE=""
# dry-run 标志
DK_DRY_RUN="${DK_DRY_RUN:-0}"
# 日志文件句柄（由 log_init 打开）
DK_LOGFILE=""
# 敏感值列表，用于脱敏
DK_SECRETS=()

# =============================================================================
# 日志
# =============================================================================

# _level_num <level_name> -> 数字
_level_num() {
    case "$1" in
        error) echo 0 ;;
        warn)  echo 1 ;;
        info)  echo 2 ;;
        debug) echo 3 ;;
        *)     echo 2 ;;
    esac
}

# _ts -> HH:MM:SS
_ts() { date '+%H:%M:%S'; }

# _ts_full -> YYYY-MM-DD HH:MM:SS
_ts_full() { date '+%Y-%m-%d %H:%M:%S'; }

# _log_prefix -> [step][node] 前缀，用于日志文件
_log_prefix() {
    local p=""
    [ -n "$DK_CURRENT_STEP" ] && p="[${DK_CURRENT_STEP}]"
    [ -n "$DK_CURRENT_NODE" ] && p="${p}[${DK_CURRENT_NODE}]"
    printf '%s' "$p"
}

# _log_write <level> <color> <message>
# 同时输出到 stderr（终端）与日志文件
_log_write() {
    local level="$1" color="$2"; shift 2
    local msg="$*"
    local prefix; prefix="$(_log_prefix)"

    # 终端输出：info 以上才显示，且 debug 仅在 debug 级别
    if [ "$(_level_num "$level")" -le "$DK_LOG_LEVEL" ]; then
        printf '%s%s%s%s %s\n' "$color" "$prefix" "${prefix:+ }" "$msg" "$C_RESET" >&2
    fi

    # 日志文件：记录所有级别（包括被过滤的）
    if [ -n "$DK_LOGFILE" ] && [ -w "$DK_LOGFILE" ]; then
        printf '%s [%s]%s %s\n' "$(_ts_full)" "$level" "$prefix" "$msg" >> "$DK_LOGFILE"
    fi
}

log_error() { _log_write error   "$C_RED"    "✗ $*"; }
log_warn()  { _log_write warn    "$C_YELLOW" "! $*"; }
log_info()  { _log_write info    "$C_RESET"  "  $*"; }
log_debug() { _log_write debug   "$C_DIM"    "· $*"; }
log_ok()    { _log_write info    "$C_GREEN"  "✓ $*"; }
log_step()  { _log_write info    "$C_CYAN$C_BOLD" "▶ $*"; }

# 输出到 stdout（供命令替换使用），不进日志
log_plain() { printf '%s\n' "$*"; }

# =============================================================================
# 错误处理
# =============================================================================

# die <message> [exit_code]
# 打印错误与建议后退出
die() {
    local msg="$1"
    local code="${2:-$DK_EXIT_FAIL}"
    log_error "$msg"
    exit "$code"
}

# die_with_hint <message> <hint> [exit_code]
# 需求 FR-05.2：失败必须给出"是什么问题 + 怎么修"
die_with_hint() {
    local msg="$1" hint="$2" code="${3:-$DK_EXIT_FAIL}"
    log_error "$msg"
    if [ -n "$hint" ]; then
        while IFS= read -r line; do
            log_info "  ${C_CYAN}→${C_RESET} $line"
        done <<< "$hint"
    fi
    exit "$code"
}

# 捕获未处理的错误
dk_on_error() {
    local code=$? line=$1 cmd=$2
    [ "$code" -eq 0 ] && return 0
    log_error "意外错误：命令 '${cmd}' 在第 ${line} 行失败，返回码 ${code}"
    log_error "日志文件：${DK_LOGFILE:-（未初始化）}"
    log_info "  如需排查，可重跑并加 --log-level debug，或查看上述日志文件"
}
# trap 'dk_on_error $LINENO "$BASH_COMMAND"' ERR
# 注：ERR trap 默认关闭，需要时由调用方显式启用，避免与业务逻辑冲突

# =============================================================================
# 脱敏
# =============================================================================

# secret_register <value>
# 注册一个需要脱敏的值（token、密码、私钥）
secret_register() {
    local v="$1"
    [ -z "$v" ] && return 0
    # 太短的值不脱敏，否则会把日志搅乱
    [ "${#v}" -lt 6 ] && return 0
    DK_SECRETS+=("$v")
}

# redact <text>
# 把已注册的敏感值替换为 ***
redact() {
    local text="$1"
    local s
    for s in "${DK_SECRETS[@]:-}"; do
        [ -z "$s" ] && continue
        # 用 bash 字符串替换（不依赖 sed，避免特殊字符问题）
        text="${text//"$s"/******}"
    done
    printf '%s' "$text"
}

# =============================================================================
# 命令执行
# =============================================================================

# run <command...>
# 执行命令，输出到日志。dry-run 时只打印。
# 返回命令的退出码。
run() {
    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] ${C_DIM}$*${C_RESET}"
        return 0
    fi
    log_debug "exec: $*"
    local out
    out="$("$@" 2>&1)"
    local rc=$?
    if [ -n "$out" ]; then
        while IFS= read -r line; do
            log_debug "  │ $line"
        done <<< "$out"
    fi
    return $rc
}

# run_capture <command...>
# 执行命令并把 stdout 存到变量 RET，stderr 进日志。
# 用于需要读取命令输出的场景。
run_capture() {
    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] ${C_DIM}$*${C_RESET}"
        RET=""
        return 0
    fi
    log_debug "exec: $*"
    local errf
    errf="$(mktemp)"
    RET="$("$@" 2>"$errf")"
    local rc=$?
    if [ -s "$errf" ]; then
        while IFS= read -r line; do log_debug "  │ $line"; done < "$errf"
    fi
    rm -f "$errf"
    return $rc
}

# run_quiet <command...>
# 执行命令，全部输出丢弃，只返回退出码。用于探测。
run_quiet() {
    [ "$DK_DRY_RUN" = "1" ] && return 0
    "$@" >/dev/null 2>&1
}

# has_cmd <name> -> 0/1
has_cmd() { command -v "$1" >/dev/null 2>&1; }

# =============================================================================
# 用户交互
# =============================================================================

# DK_ASSUME_YES=1 时跳过所有普通确认
DK_ASSUME_YES="${DK_ASSUME_YES:-0}"

# confirm <prompt> [default]
# 返回 0 表示确认。非交互环境且未设 --yes 时默认拒绝。
confirm() {
    local prompt="$1" default="${2:-n}"
    if [ "$DK_ASSUME_YES" = "1" ]; then
        log_debug "自动确认（--yes）：$prompt"
        return 0
    fi
    if [ ! -t 0 ]; then
        log_warn "非交互环境，自动按默认值 '${default}' 处理：$prompt"
        [ "$default" = "y" ]
        return $?
    fi
    local hint="[y/N]"
    [ "$default" = "y" ] && hint="[Y/n]"
    local ans
    printf '%s %s %s ' "$C_YELLOW" "$prompt" "$hint" >&2
    read -r ans
    ans="${ans:-$default}"
    case "$ans" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

# confirm_danger <prompt> <required_word>
# 危险操作：必须输入指定词（需求 7.3）
# 非交互场景下，必须通过 DK_CONFIRM_WORD 环境变量显式提供确认词，
# 否则一律拒绝（不会因为 --yes 而放行）
confirm_danger() {
    local prompt="$1" word="${2:-YES}"

    # 非交互：只接受 DK_CONFIRM_WORD 显式提供
    if [ ! -t 0 ]; then
        if [ -n "${DK_CONFIRM_WORD:-}" ] && [ "$DK_CONFIRM_WORD" = "$word" ]; then
            log_debug "非交互模式，DK_CONFIRM_WORD 已匹配，继续"
            return 0
        fi
        log_error "危险操作需要确认，但当前不是交互终端"
        log_info "  请在有 TTY 的终端中执行"
        log_info "  或在自动化脚本中显式设置: DK_CONFIRM_WORD=${word} ./deploy.sh ..."
        return 1
    fi

    printf '\n%s%s%s\n' "$C_RED$C_BOLD" "$prompt" "$C_RESET" >&2
    printf '  请输入 %s%s%s 继续，其他任意输入取消：' "$C_BOLD" "$word" "$C_RESET" >&2
    local ans
    read -r ans
    [ "$ans" = "$word" ]
}

# =============================================================================
# 步骤框架
# =============================================================================

# step_begin <name>
# 记录当前步骤与开始时间，打印分隔线
step_begin() {
    DK_CURRENT_STEP="$1"
    _DK_STEP_START="$(date +%s)"
    log_step "$1"
}

# step_end [rc]
# 打印耗时。返回 rc。
step_end() {
    local rc="${1:-0}"
    local dur=$(( $(date +%s) - ${_DK_STEP_START:-$(date +%s)} ))
    if [ "$rc" -eq 0 ]; then
        log_ok "${DK_CURRENT_STEP} 完成（${dur}s）"
    else
        log_error "${DK_CURRENT_STEP} 失败（${dur}s，返回码 ${rc}）"
    fi
    DK_CURRENT_STEP=""
    return "$rc"
}

# =============================================================================
# 通用工具
# =============================================================================

# 去空白
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# 判断字符串是否在逗号/空格分隔列表中
# in_list <needle> <haystack>
in_list() {
    local needle="$1" hay="$2"
    local IFS=', '
    local item
    for item in $hay; do
        [ "$item" = "$needle" ] && return 0
    done
    return 1
}

# 计算文件 sha256（跨平台：sha256sum 或 shasum）
sha256_of() {
    local f="$1"
    if has_cmd sha256sum; then
        sha256sum "$f" 2>/dev/null | awk '{print $1}'
    elif has_cmd shasum; then
        shasum -a 256 "$f" 2>/dev/null | awk '{print $1}'
    else
        return 1
    fi
}

# 计算字符串 sha256
sha256_str() {
    if has_cmd sha256sum; then
        printf '%s' "$1" | sha256sum | awk '{print $1}'
    elif has_cmd shasum; then
        printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
    else
        return 1
    fi
}

# 判断是否为合法 IPv4
is_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do
        [ "$o" -le 255 ] || return 1
    done
    return 0
}

# 判断是否为合法 CIDR
is_cidr() {
    local cidr="$1"
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || return 1
    is_ipv4 "${cidr%/*}" || return 1
    local bits="${cidr#*/}"
    [ "$bits" -ge 0 ] && [ "$bits" -le 32 ]
}

# 判断 CIDR 是否与另一个 CIDR 重叠
cidr_overlap() {
    local a="$1" b="$2"
    # 用 awk 做整数比较，避免 bash 大数问题
    local a_ip="${a%/*}" a_bits="${a#*/}"
    local b_ip="${b%/*}" b_bits="${b#*/}"
    local a_net b_net a_size b_size
    a_net=$(ip_to_int "$a_ip"); a_size=$(( 32 - a_bits ))
    b_net=$(ip_to_int "$b_ip"); b_size=$(( 32 - b_bits ))
    # 较长的前缀决定比较范围
    local shift=$(( a_size > b_size ? a_size : b_size ))
    local mask=$(( (1 << shift) - 1 ))
    [ "$shift" -ge 32 ] && mask=4294967295
    [ $(( a_net >> shift )) -eq $(( b_net >> shift )) ]
}

# ip_to_int <ipv4>
ip_to_int() {
    local IFS=.
    local a b c d
    read -r a b c d <<< "$1"
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

# 当前时间戳，用于文件名
timestamp() { date '+%Y%m%d-%H%M%S'; }

# 人性化字节数
human_bytes() {
    local b="${1:-0}"
    if [ "$b" -ge 1073741824 ]; then printf '%.1fG' "$(echo "$b/1073741824" | bc 2>/dev/null || echo 0)"
    elif [ "$b" -ge 1048576 ]; then printf '%.1fM' "$(echo "$b/1048576" | bc 2>/dev/null || echo 0)"
    elif [ "$b" -ge 1024 ]; then printf '%dK' $((b/1024))
    else printf '%dB' "$b"; fi
}

# 读取文件某一行（不存在返回空）
read_line() {
    local f="$1" n="${2:-1}"
    [ -f "$f" ] || return 0
    sed -n "${n}p" "$f" 2>/dev/null
}

# =============================================================================
# 日志初始化
# =============================================================================

# log_init [subcommand]
# 创建日志文件并写入头部信息
log_init() {
    local sub="${1:-main}"
    mkdir -p "$DK_LOG_DIR" 2>/dev/null || true
    local f="${DK_LOG_DIR}/deploy-$(timestamp).log"
    : > "$f" 2>/dev/null && DK_LOGFILE="$f"

    {
        echo "============================================================"
        echo " K8s 一键部署脚本 v${DK_SCRIPT_VERSION}"
        echo " 命令: ${DK_SCRIPT_NAME} ${sub} $*"
        echo " 时间: $(_ts_full)"
        echo " 主机: $(hostname 2>/dev/null || echo unknown)"
        echo " 用户: $(id -un 2>/dev/null || echo unknown)"
        echo " 目录: ${DK_ROOT}"
        echo "============================================================"
    } >> "$DK_LOGFILE" 2>/dev/null || true

    log_debug "日志文件: ${DK_LOGFILE}"
}
