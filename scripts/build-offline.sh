#!/usr/bin/env bash
# =============================================================================
# build-offline.sh - 构建离线包
#
# 产出：
#   offline/k3s                               k3s 二进制
#   offline/k3s-airgap-images-<arch>.tar      airgap 镜像包
#   offline/components/*.tar                  可选组件镜像
#   offline/MANIFEST                          版本与校验信息
#
# 用法：
#   ./scripts/build-offline.sh [--arch amd64|arm64] [--with-components]
# =============================================================================

set -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "${ROOT}/lib/common.sh"

ARCH="amd64"
WITH_COMPONENTS=0
K3S_VERSION="v1.37.3+k3s1"

# 镜像源：优先清华 TUNA，其次 GitHub
MIRROR_BASE="https://mirrors.tuna.tsinghua.edu.cn/github-release/k3s-io/k3s"
GH_BASE="https://github.com/k3s-io/k3s/releases/download"

usage() {
    cat <<EOF
构建 K3s 离线安装包

用法: $0 [选项]

选项:
  --arch <amd64|arm64>    目标架构（默认 amd64）
  --version <ver>         k3s 版本（默认 ${K3S_VERSION}）
  --with-components       同时下载可选组件镜像
  --mirror <url>          自定义下载源
  -h, --help              显示帮助

示例:
  $0 --arch amd64
  $0 --arch arm64 --with-components
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --arch) ARCH="$2"; shift 2 ;;
        --version) K3S_VERSION="$2"; shift 2 ;;
        --with-components) WITH_COMPONENTS=1; shift ;;
        --mirror) MIRROR_BASE="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数: $1" ;;
    esac
done

case "$ARCH" in
    amd64|arm64) ;;
    arm|armhf) ARCH="arm" ;;
    *) die "不支持的架构: ${ARCH}（支持 amd64 / arm64）" ;;
esac

OFFLINE_DIR="${ROOT}/offline"
mkdir -p "$OFFLINE_DIR"

log_info "=========================================="
log_info " 构建 K3s 离线包"
log_info " 版本:   ${K3S_VERSION}"
log_info " 架构:   ${ARCH}"
log_info " 输出:   ${OFFLINE_DIR}"
log_info "=========================================="

# 下载（多源回退）
download() {
    local url="$1" out="$2" desc="$3"
    if [ -f "$out" ]; then
        log_info "${desc} 已存在，跳过"
        return 0
    fi
    log_info "下载 ${desc}..."
    local tmp="${out}.part"
    if curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$tmp" "$url" 2>&1 | \
        while IFS= read -r l; do log_debug "  $l"; done; then
        mv "$tmp" "$out"
        local size
        size="$(du -h "$out" | awk '{print $1}')"
        log_ok "${desc} 完成（${size}）"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# 1. k3s 二进制
k3s_bin="${OFFLINE_DIR}/k3s"
if [ ! -f "$k3s_bin" ]; then
    url1="${MIRROR_BASE}/${K3S_VERSION}/k3s"
    url2="${GH_BASE}/${K3S_VERSION//+/%2B}/k3s"
    download "$url1" "$k3s_bin" "k3s 二进制" || \
        download "$url2" "$k3s_bin" "k3s 二进制（GitHub）" || \
        die_with_hint "k3s 二进制下载失败" \
            "1. 检查网络连通性
2. 手动下载后放入: ${k3s_bin}
3. 下载地址: ${url2}"
    chmod +x "$k3s_bin"
else
    log_info "k3s 二进制已存在"
fi

# 校验二进制完整性
if chmod +x "$k3s_bin" 2>/dev/null; then
    if "$k3s_bin" --version >/dev/null 2>&1; then
        log_ok "二进制校验通过: $("$k3s_bin" --version 2>/dev/null | head -1)"
    else
        # 在非 Linux 主机（如 Windows/Git Bash）上无法执行 Linux 二进制，属正常
        if [ "$(uname -s)" = "Linux" ]; then
            log_warn "二进制无法执行，可能架构不匹配（目标: ${ARCH}）"
        else
            log_info "跳过二进制执行校验（当前主机 $(uname -s) 无法运行 Linux 二进制）"
        fi
    fi
fi

# 校验 airgap 包完整性（ELF/OCI tar 末尾应有可读的 index 或 manifest）
_check_airgap_tar() {
    local f="$1"
    [ -f "$f" ] || return 1
    # 完整 tar 应该能列出内容且无 "Unexpected EOF"
    if tar -tf "$f" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# 2. airgap 镜像
img_tar="${OFFLINE_DIR}/k3s-airgap-images-${ARCH}.tar"
if [ -f "$img_tar" ] && ! _check_airgap_tar "$img_tar"; then
    log_error "现有 airgap 镜像包损坏（可能下载不完整），将重新下载"
    rm -f "$img_tar"
fi

if [ ! -f "$img_tar" ]; then
    url1="${MIRROR_BASE}/${K3S_VERSION}/k3s-airgap-images-${ARCH}.tar"
    url2="${GH_BASE}/${K3S_VERSION//+/%2B}/k3s-airgap-images-${ARCH}.tar"
    if ! download "$url1" "$img_tar" "airgap 镜像" && \
       ! download "$url2" "$img_tar" "airgap 镜像（GitHub）"; then
        log_warn "airgap 镜像下载失败"
        log_info "  影响：集群可启动，但系统组件（CoreDNS、网络插件）与业务 Pod 无法拉取镜像"
        log_info "  处理：在能联网的机器手动下载后放入："
        log_info "    ${OFFLINE_DIR}/k3s-airgap-images-${ARCH}.tar"
        log_info "  下载地址: ${url1}"
    fi

    # 下载后再校验
    if [ -f "$img_tar" ] && ! _check_airgap_tar "$img_tar"; then
        log_error "airgap 镜像包损坏（下载不完整），已删除"
        log_info "  可手动重新执行本脚本，或手动下载: ${url1}"
        rm -f "$img_tar"
    fi
fi

# 3. 可选组件镜像
if [ "$WITH_COMPONENTS" = "1" ]; then
    mkdir -p "${OFFLINE_DIR}/components"
    log_info "下载可选组件镜像..."
    log_warn "此步骤需要能访问镜像仓库，当前环境可能受限"

    local_images=(
        "registry.k8s.io/metrics-server/metrics-server:v0.7.2"
        "quay.io/prometheus/prometheus:v2.53.0"
        "grafana/grafana:11.1.0"
        "grafana/loki:3.1.0"
        "grafana/promtail:3.1.0"
    )
    local img fname
    for img in "${local_images[@]}"; do
        local fname
        fname="$(echo "$img" | tr '/:' '__').tar"
        if [ -f "${OFFLINE_DIR}/components/${fname}" ]; then
            continue
        fi
        log_info "  ${img}"
        if has_cmd docker; then
            docker pull "$img" >/dev/null 2>&1 && \
                docker save "$img" -o "${OFFLINE_DIR}/components/${fname}" 2>/dev/null && \
                log_ok "    已保存" || log_warn "    跳过（拉取失败）"
        fi
    done
fi

# 4. 生成清单
MANIFEST="${OFFLINE_DIR}/MANIFEST"
{
    echo "# K3s 离线包清单"
    echo "# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "version=${K3S_VERSION}"
    echo "arch=${ARCH}"
    echo ""
    echo "# 文件校验和"
    cd "$OFFLINE_DIR"
    for f in k3s k3s-airgap-images-${ARCH}.tar; do
        [ -f "$f" ] || continue
        sum="$(sha256_of "$f")"
        size="$(stat -c %s "$f" 2>/dev/null || echo 0)"
        echo "file=${f}"
        echo "size=${size}"
        echo "sha256=${sum}"
        echo ""
    done
} > "$MANIFEST"

log_ok "离线包构建完成"
log_info ""
log_info "内容："
ls -lh "$OFFLINE_DIR" | grep -vE "^total|^d" | awk '{printf "  %-45s %s\n", $9, $5}'
log_info ""
log_info "下一步："
log_info "  1. 将 offline/ 目录整体复制到目标机器"
log_info "  2. 在目标机器执行: ./deploy.sh install --offline"
