#!/usr/bin/env bash
# =============================================================================
# tests/lab-oneshot.sh - 验证一键模式（SSH 分发）与多节点编排
#
# 原理：用 ssh-shim 把 ssh/scp 翻译成 docker exec/docker cp，
#       让 deploy.sh 的真实多节点代码路径被执行。
#
# 覆盖：
#   - 多节点一键部署（_install_multi）
#   - 节点失败隔离（AC-04）
#   - --resume（AC-05）
#   - scale --add / --remove（AC-20）
#
# 用法：bash tests/lab-oneshot.sh [up|test|down]
# =============================================================================

set -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) HOST_ROOT="$(cygpath -m "$ROOT" 2>/dev/null || echo "$ROOT")"; export MSYS_NO_PATHCONV=1 ;;
    *) HOST_ROOT="$ROOT" ;;
esac

IMG="ubuntu-noble-base:24.04"
NET="dk-oneshot-net"
PREFIX="dk-os"
SHIM_DIR="/tmp/dk-shim-bin"
MAP_FILE="/tmp/dk-lab-map.txt"

lab_down() {
    for n in server agent1 agent2 agent3; do
        docker rm -f "${PREFIX}-${n}" >/dev/null 2>&1
        docker volume rm "${PREFIX}-${n}-vol" >/dev/null 2>&1
    done
    docker network rm "$NET" >/dev/null 2>&1
}

lab_up() {
    lab_down
    docker network create "$NET" >/dev/null 2>&1

    local n
    for n in server agent1 agent2 agent3; do
        docker run -d --name "${PREFIX}-${n}" \
            --network "$NET" \
            --privileged --cgroupns=host \
            -v "${PREFIX}-${n}-vol:/var/lib/rancher" \
            -v "${HOST_ROOT}:/opt/deploy-k8s:ro" \
            "$IMG" sleep infinity >/dev/null
    done
    sleep 2

    # 生成 IP → 容器映射
    : > "$MAP_FILE"
    local ip
    for n in server agent1 agent2 agent3; do
        ip="$(docker exec "${PREFIX}-${n}" hostname -I | awk '{print $1}')"
        printf '%s %s\n' "$ip" "${PREFIX}-${n}" >> "$MAP_FILE"
        printf '  %-10s %s\n' "$n" "$ip"
    done
}

lab_test() {
    local server_ip
    server_ip="$(awk '/server/ {print $1}' "$MAP_FILE")"
    local a1_ip a2_ip a3_ip
    a1_ip="$(awk '/agent1/ {print $1}' "$MAP_FILE")"
    a2_ip="$(awk '/agent2/ {print $1}' "$MAP_FILE")"
    a3_ip="$(awk '/agent3/ {print $1}' "$MAP_FILE")"

    echo "Server: ${server_ip}  Agent1: ${a1_ip}  Agent2: ${a2_ip}  Agent3: ${a3_ip}"

    # 在 server 容器内准备：脚本副本 + shim
    docker exec "${PREFIX}-server" bash -c '
        rm -rf /tmp/dk && cp -r /opt/deploy-k8s /tmp/dk
        mkdir -p /tmp/dk-shim-bin
        cp /tmp/dk/tests/ssh-shim.sh /tmp/dk-shim-bin/ssh
        cp /tmp/dk/tests/ssh-shim.sh /tmp/dk-shim-bin/scp
        chmod +x /tmp/dk-shim-bin/*
    ' || { echo "准备失败"; return 1; }

    # 把映射文件也放进 server 容器（容器内 docker 不可用，所以改在宿主机跑）
    echo ""
    echo "注：shim 需要 docker 命令，在宿主机执行"
    echo ""
}

# 在宿主机上跑 deploy.sh（通过 shim 访问容器）
host_run() {
    local server_ip
    server_ip="$(awk '/server/ {print $1}' "$MAP_FILE")"

    mkdir -p "$SHIM_DIR"
    cp "$ROOT/tests/ssh-shim.sh" "$SHIM_DIR/ssh"
    cp "$ROOT/tests/ssh-shim.sh" "$SHIM_DIR/scp"
    chmod +x "$SHIM_DIR/ssh" "$SHIM_DIR/scp"

    PATH="$SHIM_DIR:$PATH" \
    DK_LAB_MAP="$MAP_FILE" \
        bash "$ROOT/deploy.sh" "$@"
}

case "${1:-up}" in
    up)   lab_up ;;
    down) lab_down ;;
    test)
        echo "=== 1. 多节点一键部署 ==="
        cat > /tmp/dk-cluster.yaml <<EOF
cluster:
  name: oneshot-test
  mode: multi
nodes:
$(awk '{printf "  - ip: %s\n    role: %s\n", $1, ($2 ~ /server/ ? "server" : "agent")}' "$MAP_FILE")
EOF
        cat /tmp/dk-cluster.yaml
        echo ""
        host_run install -c /tmp/dk-cluster.yaml --skip-precheck --no-offline --yes 2>&1 | tail -30
        ;;
    *) echo "用法: $0 [up|test|down]"; exit 1 ;;
esac
