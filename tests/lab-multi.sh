
#!/usr/bin/env bash
# =============================================================================
# tests/lab-multi.sh - 多节点实验室测试
#
# 在 Docker 里起 3 个容器模拟 3 台机器：
#   dk-server  (k3s server)
#   dk-agent1  (k3s agent)
#   dk-agent2  (k3s agent)
#
# 用法：bash tests/lab-multi.sh [up|down|test]
# =============================================================================


LAB_NET="dk-lab-net"
LAB_IMG="ubuntu-noble-base:24.04"
LAB_PREFIX="dk-lab"

lab_up() {
    lab_down
    echo "创建网络..."
    docker network create "$LAB_NET" >/dev/null 2>&1

    local n
    for n in server agent1 agent2; do
        echo "启动 ${LAB_PREFIX}-${n}..."
        docker run -d --name "${LAB_PREFIX}-${n}" \
            --network "$LAB_NET" \
            --privileged --cgroupns=host \
            -v "${LAB_PREFIX}-${n}-data:/var/lib/rancher" \
            -v "F:/devops-k8s/deploy-k8s:/opt/deploy-k8s:ro" \
            "$LAB_IMG" sleep infinity >/dev/null
        docker exec "${LAB_PREFIX}-${n}" bash -c "cp -r /opt/deploy-k8s /tmp/dk" >/dev/null
    done

    echo "等待容器就绪..."
    sleep 2
    docker exec "${LAB_PREFIX}-server" hostname -I | awk '{print "server IP: "$1}'
    docker exec "${LAB_PREFIX}-agent1" hostname -I | awk '{print "agent1 IP: "$1}'
    docker exec "${LAB_PREFIX}-agent2" hostname -I | awk '{print "agent2 IP: "$1}'
}

lab_down() {
    local n
    for n in server agent1 agent2; do
        docker rm -f "${LAB_PREFIX}-${n}" >/dev/null 2>&1
        docker volume rm "${LAB_PREFIX}-${n}-data" >/dev/null 2>&1
    done
    docker network rm "$LAB_NET" >/dev/null 2>&1
}

lab_test() {
    local srv_ip
    srv_ip="$(docker exec "${LAB_PREFIX}-server" hostname -I | awk '{print $1}')"
    echo "Server IP: ${srv_ip}"

    echo ""
    echo "=== [1/3] 在 server 上安装 ==="
    docker exec "${LAB_PREFIX}-server" bash -c "
        cd /tmp/dk && ./deploy.sh install --mode single --node-ip ${srv_ip} --skip-precheck 2>&1 | tail -20
    "

    echo ""
    echo "=== [2/3] 提取 token ==="
    local token
    token="$(docker exec "${LAB_PREFIX}-server" bash -c 'cat /var/lib/rancher/k3s/server/agent-token 2>/dev/null || cat /var/lib/rancher/k3s/server/token 2>/dev/null')"
    if [ -z "$token" ]; then
        echo "✗ 无法获取 token"
        return 1
    fi
    echo "token 长度: ${#token}"

    echo ""
    echo "=== [3/3] 在 agent 节点执行 join ==="
    local a
    for a in agent1 agent2; do
        local ip
        ip="$(docker exec "${LAB_PREFIX}-${a}" hostname -I | awk '{print $1}')"
        echo "--- ${a} (${ip}) ---"
        docker exec "${LAB_PREFIX}-${a}" bash -c "
            cd /tmp/dk && ./deploy.sh join --server https://${srv_ip}:6443 --token '${token}' --node-ip ${ip} --skip-precheck 2>&1 | tail -15
        "
    done

    echo ""
    echo "=== 集群状态 ==="
    docker exec "${LAB_PREFIX}-server" bash -c '
        /usr/local/bin/k3s kubectl get nodes -o wide 2>&1
    '
}

case "${1:-up}" in
    up)   lab_up ;;
    down) lab_down ;;
    test) lab_test ;;
    *)    echo "用法: $0 [up|down|test]"; exit 1 ;;
esac
