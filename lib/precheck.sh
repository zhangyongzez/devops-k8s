#!/usr/bin/env bash
# =============================================================================
# precheck.sh - 前置环境检查（需求 FR-02）
#
# 三档结果：PASS / WARN / FAIL
# 每项失败必须给出"是什么问题 + 怎么修"
# =============================================================================

if [ -n "${__DK_PRECHECK_SH:-}" ]; then return 0; fi
__DK_PRECHECK_SH=1

# 检查结果
declare -gA PC_RESULT=()   # name -> PASS|WARN|FAIL
declare -gA PC_DETAIL=()   # name -> 说明
declare -gA PC_HINT=()     # name -> 修复建议
PC_ORDER=()
PC_FAIL_COUNT=0
PC_WARN_COUNT=0

# 按显示宽度填充（中文占 2 列）
# 优先用 wc -L；不可用时退化为按字节估算（UTF-8 中文 3 字节 ≈ 2 列）
_DK_WC_L_OK=""
_pad_display() {
    local s="$1" target="$2"
    local width pad

    if [ -z "$_DK_WC_L_OK" ]; then
        if [ "$(printf '中\n' | wc -L 2>/dev/null)" = "2" ]; then
            _DK_WC_L_OK=1
        else
            _DK_WC_L_OK=0
        fi
    fi

    if [ "$_DK_WC_L_OK" = "1" ]; then
        width=$(printf '%s\n' "$s" | wc -L)
    else
        # 回退：字节数 - 中文字符数，得到显示宽度
        local bytes chars
        bytes=$(printf '%s' "$s" | wc -c)
        chars=$(printf '%s' "$s" | LC_ALL=C.UTF-8 awk '{print length($0)}' 2>/dev/null)
        if [ -z "$chars" ] || [ "$chars" -gt "$bytes" ] 2>/dev/null; then
            # awk 不支持 UTF-8，按纯 ASCII 处理
            width=$bytes
        else
            # 中文字符数 = (bytes - chars) / 2（每个中文 3 字节但显示 2 列）
            width=$(( chars + (bytes - chars) / 2 ))
        fi
    fi

    pad=$(( target - width ))
    [ "$pad" -lt 0 ] && pad=0
    printf '%s' "$s"
    [ "$pad" -gt 0 ] && printf '%*s' "$pad" '' || true
}

# _pc <name> <result> <detail> [hint]
_pc() {
    local name="$1" result="$2" detail="$3" hint="${4:-}"
    PC_ORDER+=("$name")
    PC_RESULT[$name]="$result"
    PC_DETAIL[$name]="$detail"
    PC_HINT[$name]="$hint"
    case "$result" in
        FAIL) PC_FAIL_COUNT=$((PC_FAIL_COUNT + 1)) ;;
        WARN) PC_WARN_COUNT=$((PC_WARN_COUNT + 1)) ;;
    esac

    local icon color
    case "$result" in
        PASS) icon="✓"; color="$C_GREEN" ;;
        WARN) icon="!"; color="$C_YELLOW" ;;
        FAIL) icon="✗"; color="$C_RED" ;;
    esac
    printf '  %s%s%s %s %s\n' "$color" "$icon" "$C_RESET" "$(_pad_display "$name" 22)" "$detail" >&2
    if [ -n "$DK_LOGFILE" ] && [ -w "$DK_LOGFILE" ]; then
        printf '%s [%s] [%s] %s | %s\n' "$(_ts_full)" "$result" "$name" "$detail" "$hint" >> "$DK_LOGFILE"
    fi
}

# =============================================================================
# 各项检查
# =============================================================================

check_os() {
    local os="" ver=""
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release 2>/dev/null
        os="${ID:-unknown}"
        ver="${VERSION_ID:-0}"
    elif [ -f /etc/redhat-release ]; then
        os="rhel"
        ver="$(grep -oE '[0-9]+' /etc/redhat-release | head -1)"
    else
        _pc "操作系统" "WARN" "无法识别发行版" "确认是主流 Linux 发行版（Ubuntu/Debian/CentOS/RHEL/Rocky/Alma）"
        return
    fi

    local supported=0
    case "$os" in
        ubuntu) [ "${ver%%.*}" -ge 20 ] && supported=1 ;;
        debian) [ "${ver%%.*}" -ge 11 ] && supported=1 ;;
        centos) [ "${ver%%.*}" -ge 7 ] && supported=1 ;;
        rhel|rocky|almalinux|ol) [ "${ver%%.*}" -ge 8 ] && supported=1 ;;
        fedora) supported=1 ;;
        kylin|uos|openeuler) supported=1 ;;   # 国产化
        *) supported=0 ;;
    esac

    if [ "$supported" = "1" ]; then
        _pc "操作系统" "PASS" "${os} ${ver}"
    else
        _pc "操作系统" "WARN" "${os} ${ver} 未在验证列表" \
            "支持：Ubuntu 20.04+ / Debian 11+ / CentOS 7+ / RHEL 8+ / Rocky / AlmaLinux"
    fi
}

check_arch() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)
            _pc "系统架构" "PASS" "x86_64"
            ;;
        aarch64|arm64)
            _pc "系统架构" "PASS" "ARM64"
            ;;
        *)
            _pc "系统架构" "FAIL" "不支持的架构: $arch" \
                "仅支持 x86_64 与 aarch64/ARM64"
            ;;
    esac
}

check_kernel() {
    local kv
    kv="$(uname -r)"
    local major minor
    major="$(echo "$kv" | cut -d. -f1)"
    minor="$(echo "$kv" | cut -d. -f2)"
    if [ "$major" -gt 4 ] || { [ "$major" -eq 4 ] && [ "$minor" -ge 15 ]; }; then
        _pc "内核版本" "PASS" "$kv"
    elif [ "$major" -eq 3 ] && [ "$minor" -ge 10 ]; then
        _pc "内核版本" "WARN" "$kv（建议 4.15+）" "建议升级内核以获得完整 cgroup v2 支持"
    else
        _pc "内核版本" "FAIL" "$kv（过低）" "K3s 需要 4.15+；请升级内核或更换系统镜像"
    fi
}

check_cpu() {
    local cores
    cores="$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null || echo 0)"
    if [ "$cores" -ge 2 ]; then
        _pc "CPU 核数" "PASS" "${cores} 核"
    elif [ "$cores" -eq 1 ]; then
        _pc "CPU 核数" "WARN" "1 核（建议 ≥2）" "单核可运行但性能受限，生产环境建议 2 核以上"
    else
        _pc "CPU 核数" "FAIL" "无法读取" "请确认 /proc/cpuinfo 可读"
    fi
}

check_mem() {
    local mem_mb
    mem_mb="$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
    if [ "$mem_mb" -ge 1900 ]; then
        _pc "内存" "PASS" "${mem_mb} MB"
    elif [ "$mem_mb" -ge 1000 ]; then
        _pc "内存" "WARN" "${mem_mb} MB（建议 ≥2G）" "控制平面建议 2G 以上，否则可能 OOM"
    else
        _pc "内存" "FAIL" "${mem_mb} MB（不足）" "至少需要 1G，建议 2G 以上"
    fi
}

check_disk() {
    local dir="${1:-/var/lib}"
    [ -d "$dir" ] || dir="/"
    local avail_kb
    avail_kb="$(df -Pk "$dir" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
    local avail_gb=$((avail_kb / 1024 / 1024))
    if [ "$avail_gb" -ge 20 ]; then
        _pc "根分区空间" "PASS" "${avail_gb}G 可用（$dir）"
    elif [ "$avail_gb" -ge 10 ]; then
        _pc "根分区空间" "WARN" "${avail_gb}G 可用（建议 ≥20G）" "镜像与数据将占用较多空间，建议扩容"
    else
        _pc "根分区空间" "FAIL" "${avail_gb}G 可用（不足）" "至少需要 10G，建议 20G 以上"
    fi
}

check_swap() {
    local swap
    swap="$(awk '/SwapTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if [ "$swap" -eq 0 ]; then
        _pc "Swap" "PASS" "已关闭"
    else
        _pc "Swap" "WARN" "已开启（${swap}KB）" "K8s 要求关闭 swap；脚本会自动关闭并注释 /etc/fstab（--fix 或默认行为）"
    fi
}

check_kernel_modules() {
    local missing=()
    local m
    for m in overlay br_netfilter; do
        if ! lsmod 2>/dev/null | grep -q "^${m} "; then
            # 可能已编入内核
            if ! grep -q "^${m}$" /proc/modules 2>/dev/null; then
                missing+=("$m")
            fi
        fi
    done
    if [ ${#missing[@]} -eq 0 ]; then
        _pc "内核模块" "PASS" "overlay / br_netfilter 已加载"
    else
        _pc "内核模块" "WARN" "未加载: ${missing[*]}" "脚本会自动 modprobe 并写入 /etc/modules-load.d"
    fi
}

check_sysctl() {
    local v4 v6
    v4="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)"
    v6="$(cat /proc/sys/net/bridge/bridge-nf-call-iptables 2>/dev/null || echo 1)"
    if [ "$v4" = "1" ] && [ "$v6" = "1" ]; then
        _pc "sysctl 转发" "PASS" "ip_forward=1, bridge-nf-call-iptables=1"
    else
        _pc "sysctl 转发" "WARN" "ip_forward=$v4, bridge-nf=$v6" "脚本会自动写入 /etc/sysctl.d/99-kubernetes.conf 并生效"
    fi
}

check_time_sync() {
    local sync_ok=0
    if has_cmd timedatectl && [ -d /run/systemd/system ]; then
        if timedatectl status 2>/dev/null | grep -q "System clock synchronized: yes"; then
            sync_ok=1
        fi
    elif has_cmd chronyc; then
        chronyc tracking 2>/dev/null | grep -q "Leap status.*Normal" && sync_ok=1
    elif has_cmd ntpq; then
        ntpq -p 2>/dev/null | grep -q '^\*' && sync_ok=1
    fi

    if [ "$sync_ok" = "1" ]; then
        _pc "时间同步" "PASS" "已同步"
    else
        _pc "时间同步" "WARN" "未检测到同步状态" "安装并启用 chrony 或 systemd-timesyncd；多节点时间差 >5s 会导致证书错误"
    fi
}

check_hostname() {
    local hn
    hn="$(hostname 2>/dev/null)"
    if [ -z "$hn" ]; then
        _pc "主机名" "FAIL" "无法读取主机名" "执行 hostnamectl set-hostname <name>"
        return
    fi
    if [ "$hn" = "localhost" ] || [ "$hn" = "localhost.localdomain" ]; then
        _pc "主机名" "WARN" "为默认值 ${hn}" "执行 hostnamectl set-hostname <唯一名称>"
        return
    fi
    # 检查 hosts 解析
    if grep -qE "^\s*[0-9.]+\s+${hn}\b" /etc/hosts 2>/dev/null; then
        _pc "主机名" "PASS" "${hn}（hosts 可解析）"
    else
        _pc "主机名" "WARN" "${hn}（/etc/hosts 无对应记录）" "建议在 /etc/hosts 添加: 127.0.1.1 ${hn}"
    fi
}

check_selinux() {
    if ! has_cmd getenforce; then
        _pc "SELinux" "PASS" "未安装"
        return
    fi
    local st
    st="$(getenforce 2>/dev/null || echo Unknown)"
    case "$st" in
        Enforcing)
            _pc "SELinux" "WARN" "Enforcing" \
                "K3s 支持 SELinux 但需额外配置；如遇权限问题可临时 setenforce 0（不推荐生产）"
            ;;
        Permissive)
            _pc "SELinux" "PASS" "Permissive"
            ;;
        *)
            _pc "SELinux" "PASS" "Disabled"
            ;;
    esac
}

check_firewall() {
    if [ "${CFG[disable_firewall_check]:-0}" = "1" ]; then
        _pc "防火墙" "WARN" "检查已跳过（--disable-firewall-check）" "请自行确保端口已放行"
        return
    fi
    local active=""
    if has_cmd systemctl && [ -d /run/systemd/system ]; then
        timeout 3 systemctl is-active firewalld >/dev/null 2>&1 && active="firewalld"
        timeout 3 systemctl is-active ufw >/dev/null 2>&1 && active="${active:+$active,}ufw"
    fi
    if [ -z "$active" ]; then
        _pc "防火墙" "PASS" "未启用"
    else
        _pc "防火墙" "WARN" "运行中: ${active}" \
            "需放行端口: ${CFG[api_port]:-6443}/tcp 10250/tcp 2379-2380/tcp 8472/udp 和 Pod/Service 网段"
    fi
}

check_ports() {
    local port="${CFG[api_port]:-6443}"
    local occupied=""
    if has_cmd ss; then
        occupied="$(ss -lntp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print $0}' | head -1)"
    elif has_cmd netstat; then
        occupied="$(netstat -lntp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print $0}' | head -1)"
    fi
    if [ -z "$occupied" ]; then
        _pc "API 端口 ${port}" "PASS" "未被占用"
    else
        local proc
        proc="$(echo "$occupied" | awk '{print $NF}')"
        _pc "API 端口 ${port}" "FAIL" "已被占用: ${proc}" \
            "执行 ss -lntp | grep :${port} 定位进程；停止该服务或改用 --api-port 指定其他端口"
    fi
}

check_privilege() {
    if [ "$(id -u)" -eq 0 ]; then
        _pc "执行权限" "PASS" "root"
        return
    fi
    if has_cmd sudo && sudo -n true 2>/dev/null; then
        _pc "执行权限" "PASS" "sudo 免密可用"
    else
        _pc "执行权限" "FAIL" "非 root 且 sudo 不可免密" \
            "请以 root 执行，或配置 sudo 免密: echo '$(id -un) ALL=(ALL) NOPASSWD:ALL' >> /etc/sudoers.d/k8s"
    fi
}

check_existing_k8s() {
    local found=""
    if has_cmd k3s && [ -d /run/systemd/system ] && timeout 3 systemctl is-active k3s >/dev/null 2>&1; then
        found="k3s 服务运行中"
    elif [ -f /etc/rancher/k3s/k3s.yaml ]; then
        found="k3s 配置存在"
    elif has_cmd kubectl && kubectl version --request-timeout=2s >/dev/null 2>&1; then
        found="kubectl 可连接集群"
    fi
    if [ -z "$found" ]; then
        _pc "已有集群" "PASS" "未检测到"
    else
        _pc "已有集群" "WARN" "检测到 ${found}" \
            "如需重装请先执行 uninstall；或使用 --force 覆盖"
    fi
}

check_node_ip() {
    local ip="${CFG[node_ip]:-}"
    if [ -n "$ip" ]; then
        if is_ipv4 "$ip"; then
            _pc "节点 IP" "PASS" "指定: ${ip}"
        else
            _pc "节点 IP" "FAIL" "格式无效: ${ip}" "使用 --node-ip 指定合法 IPv4 地址"
        fi
        return
    fi

    # 自动探测：列出所有非 lo 的 IPv4
    local candidates=()
    local line
    if has_cmd ip; then
        while IFS= read -r line; do
            candidates+=("$line")
        done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2" "$4}')
    elif has_cmd hostname; then
        # 无 iproute2 时回退到 hostname -I
        while IFS= read -r line; do
            candidates+=("$line")
        done < <(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | sed 's/^/eth0 /')
    fi
    if [ ${#candidates[@]} -eq 0 ] && has_cmd ifconfig; then
        while IFS= read -r line; do
            candidates+=("$line")
        done < <(ifconfig 2>/dev/null | awk '/inet /{print $1, $2}' | grep -v 127.0.0.1)
    fi

    if [ ${#candidates[@]} -eq 0 ]; then
        _pc "节点 IP" "WARN" "无法自动探测" "请使用 --node-ip 显式指定集群通信 IP"
    elif [ ${#candidates[@]} -eq 1 ]; then
        _pc "节点 IP" "PASS" "自动: ${candidates[0]}"
    else
        _pc "节点 IP" "WARN" "检测到多网卡，请确认" \
            "候选: $(printf '%s; ' "${candidates[@]}") 使用 --node-ip 指定，避免误绑公网网卡"
    fi
}

check_dns() {
    local host="${CFG[registry_mirror]:-}"
    host="${host%%,*}"
    if [ -z "$host" ]; then
        _pc "网络连通性" "PASS" "离线模式，跳过外网检查"
        return
    fi
    host="${host#*//}"
    host="${host%%/*}"
    if has_cmd getent && getent hosts "$host" >/dev/null 2>&1; then
        _pc "网络连通性" "PASS" "${host} 可解析"
    else
        _pc "网络连通性" "WARN" "${host} 无法解析" "内网环境请在 /etc/hosts 配置域名解析，或改用 IP 直连"
    fi
}

check_offline_dir() {
    local dir="${CFG[offline_dir]}"

    if [ "${CFG[offline]}" != "1" ]; then
        # 在线模式：离线包可有可无
        if [ -d "$dir" ] && [ -f "${dir}/k3s" ]; then
            _pc "离线包" "PASS" "在线模式（离线包已就绪: ${dir}）"
        else
            _pc "离线包" "PASS" "在线模式，不需要离线包"
        fi
        return
    fi

    if [ ! -d "$dir" ]; then
        _pc "离线包" "WARN" "目录不存在: ${dir}" "使用 --offline-dir 指定，或执行 scripts/build-offline.sh 构建"
        return
    fi
    local missing=()
    local has_bin=1 has_img=1
    [ -f "${dir}/k3s" ] || { missing+=("k3s 二进制"); has_bin=0; }
    ls "${dir}"/k3s-airgap-images-*.tar* >/dev/null 2>&1 || { missing+=("airgap 镜像包"); has_img=0; }

    if [ ${#missing[@]} -eq 0 ]; then
        local size
        size="$(du -sh "$dir" 2>/dev/null | awk '{print $1}')"
        _pc "离线包" "PASS" "${dir}（${size}）"
    elif [ "$has_bin" = "1" ] && [ "$has_img" = "0" ]; then
        # 有二进制、缺镜像：能起集群，但业务 Pod 拉不到镜像
        _pc "离线包" "WARN" "缺少 airgap 镜像包" \
            "集群可启动，但业务 Pod 将无法拉取镜像；执行 scripts/build-offline.sh 补全"
    else
        _pc "离线包" "FAIL" "缺少: ${missing[*]}" \
            "执行 scripts/build-offline.sh 构建离线包，或从交付介质复制到 ${dir}"
    fi
}

# =============================================================================
# 汇总
# =============================================================================

precheck_report() {
    local out="$1"
    {
        echo "============================================================"
        echo " 前置检查报告"
        echo " 时间: $(date '+%Y-%m-%d %H:%M:%S')"
        echo " 主机: $(hostname) / $(uname -r) / $(uname -m)"
        echo "============================================================"
        echo ""
        local name
        for name in "${PC_ORDER[@]}"; do
            printf '%-4s %-30s %s\n' "[${PC_RESULT[$name]}]" "$name" "${PC_DETAIL[$name]}"
            if [ -n "${PC_HINT[$name]}" ] && [ "${PC_RESULT[$name]}" != "PASS" ]; then
                printf '       → %s\n' "${PC_HINT[$name]}"
            fi
        done
        echo ""
        echo "------------------------------------------------------------"
        echo "通过: $(( ${#PC_ORDER[@]} - PC_FAIL_COUNT - PC_WARN_COUNT ))   警告: ${PC_WARN_COUNT}   失败: ${PC_FAIL_COUNT}"
        echo "------------------------------------------------------------"
    } > "$out"
}

# precheck_run
# 执行全部检查。返回 0=全通过(含警告)，3=有失败项
precheck_run() {
    PC_RESULT=(); PC_DETAIL=(); PC_HINT=(); PC_ORDER=()
    PC_FAIL_COUNT=0; PC_WARN_COUNT=0

    log_info "${C_BOLD}环境检查${C_RESET}"

    check_os
    check_arch
    check_kernel
    check_cpu
    check_mem
    check_disk "${CFG[data_dir]:-/var/lib}"
    check_swap
    check_kernel_modules
    check_sysctl
    check_time_sync
    check_hostname
    check_selinux
    check_firewall
    check_ports
    check_privilege
    check_existing_k8s
    check_node_ip
    check_dns
    check_offline_dir

    local total=${#PC_ORDER[@]}
    log_info "检查完成：${total} 项，警告 ${PC_WARN_COUNT}，失败 ${PC_FAIL_COUNT}"

    mkdir -p "$DK_REPORT_DIR" 2>/dev/null
    local rpt="${DK_REPORT_DIR}/precheck-$(timestamp).txt"
    precheck_report "$rpt"
    log_info "报告已保存: ${rpt}"

    if [ "$PC_FAIL_COUNT" -gt 0 ]; then
        log_error "存在 ${PC_FAIL_COUNT} 项失败检查，请先修复后重试"
        return $DK_EXIT_PRECHECK
    fi
    return 0
}

# precheck_fix - 只修复可自动修复项（需求 FR-02.3）
precheck_fix() {
    local fixed=0

    # swap
    local swap
    swap="$(awk '/SwapTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if [ "$swap" -ne 0 ]; then
        if [ "$DK_DRY_RUN" = "1" ]; then
            log_info "[dry-run] 将关闭 swap 并注释 /etc/fstab"
        else
            log_info "关闭 swap..."
            swapoff -a 2>/dev/null && \
                sed -i '/[[:space:]]swap[[:space:]]/s/^\([^#]\)/#\1/' /etc/fstab 2>/dev/null
            fixed=$((fixed + 1))
        fi
    fi

    # 内核模块
    local m
    for m in overlay br_netfilter; do
        if ! lsmod 2>/dev/null | grep -q "^${m} "; then
            if [ "$DK_DRY_RUN" = "1" ]; then
                log_info "[dry-run] 将加载模块 ${m} 并写入 /etc/modules-load.d/k8s.conf"
            else
                modprobe "$m" 2>/dev/null
                mkdir -p /etc/modules-load.d
                grep -qx "$m" /etc/modules-load.d/k8s.conf 2>/dev/null || \
                    echo "$m" >> /etc/modules-load.d/k8s.conf
                fixed=$((fixed + 1))
            fi
        fi
    done

    # sysctl
    if [ "$DK_DRY_RUN" = "1" ]; then
        log_info "[dry-run] 将写入 /etc/sysctl.d/99-kubernetes.conf"
    else
        cat > /etc/sysctl.d/99-kubernetes.conf <<'SYSCTL'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
SYSCTL
        sysctl --system >/dev/null 2>&1
        fixed=$((fixed + 1))
    fi

    log_ok "已修复 ${fixed} 项"
}
