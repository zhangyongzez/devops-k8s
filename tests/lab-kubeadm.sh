#!/bin/bash
# =============================================================================
# lab-kubeadm.sh - 在 Docker 容器中验证 kubeadm 引擎
#
# 前提：已执行 scripts/pull-k8s-binaries.py 和 pull-k8s-images.py
#       offline/bin/ 和 offline/k8s-images/ 已就绪
#
# 用法：bash tests/lab-kubeadm.sh [up|test|down]
# =============================================================================

# ---------------------------------------------------------------------------
# 阶段 1：准备容器
# ---------------------------------------------------------------------------
prepare() {
    echo "=== 启动 kubeadm 测试容器 ==="
    docker rm -f dk-kubeadm >/dev/null 2>&1
    docker volume rm dk-kubeadm-vol >/dev/null 2>&1
    docker run -d --name dk-kubeadm --privileged --cgroupns=host \
        -v dk-kubeadm-vol:/var/lib/containerd \
        -v "F:/devops-k8s/deploy-k8s:/opt/deploy-k8s:ro" \
        ubuntu-noble-base:24.04 sleep infinity >/dev/null
    sleep 2
    echo "  IP: $(docker exec dk-kubeadm hostname -I | tr -d ' ')"
}

# ---------------------------------------------------------------------------
# 阶段 2：安装二进制
# ---------------------------------------------------------------------------
install_binaries() {
    echo "=== 安装二进制 ==="
    docker exec -i dk-kubeadm bash <<'EOS'
for b in kubeadm kubelet kubectl containerd ctr runc containerd-shim-runc-v2 ip conntrack ethtool; do
    if [ -f "/opt/deploy-k8s/offline/bin/$b" ]; then
        cp "/opt/deploy-k8s/offline/bin/$b" /usr/local/bin/"$b"
        chmod +x /usr/local/bin/"$b"
    else
        echo "  缺少: $b"
    fi
done
kubeadm version -o short
kubelet --version
containerd --version
EOS
}

# ---------------------------------------------------------------------------
# 阶段 3：启动 containerd
# ---------------------------------------------------------------------------
start_containerd() {
    echo "=== 启动 containerd ==="
    docker exec dk-kubeadm bash -c '
        mkdir -p /etc/containerd /run/containerd
        cat > /etc/containerd/config.toml <<EOF
version = 2
root = "/var/lib/containerd"
state = "/run/containerd"
[plugins."io.containerd.grpc.v1.cri"]
  sandbox_image = "registry.k8s.io/pause:3.10"
  [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc]
    runtime_type = "io.containerd.runc.v2"
    [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options]
      SystemdCgroup = false
EOF
        nohup containerd > /var/log/containerd.log 2>&1 &
        for i in $(seq 1 20); do
            [ -S /run/containerd/containerd.sock ] && { echo "  containerd ready (${i}s)"; break; }
            sleep 1
        done
    '
}

# ---------------------------------------------------------------------------
# 阶段 4：导入镜像
# ---------------------------------------------------------------------------
import_images() {
    echo "=== 导入 k8s 镜像 ==="
    docker exec dk-kubeadm bash -c '
        ok=0
        for d in /opt/deploy-k8s/offline/k8s-images/*/; do
            [ -f "$d/image.tar" ] || continue
            ctr --address /run/containerd/containerd.sock -n k8s.io images import "$d/image.tar" >/dev/null 2>&1 \
                && ok=$((ok+1))
        done
        echo "  已导入 $ok 个镜像"
        ctr --address /run/containerd/containerd.sock -n k8s.io images ls -q 2>/dev/null | grep -v "^sha256" | wc -l
    '
}

# ---------------------------------------------------------------------------
# 阶段 5：kubeadm init
# ---------------------------------------------------------------------------
do_init() {
    echo "=== kubeadm init ==="
    local HERE
    HERE="$(cd "$(dirname "$0")" && pwd)"
    docker exec -i dk-kubeadm bash < "${HERE}/container-init.sh"
}

# ---------------------------------------------------------------------------
# 阶段 6：启动 kubelet 并验证
# ---------------------------------------------------------------------------
start_kubelet_and_verify() {
    echo "=== 启动 kubelet 并验证 ==="
    local HERE
    HERE="$(cd "$(dirname "$0")" && pwd)"
    docker exec -i dk-kubeadm bash < "${HERE}/container-kubelet.sh"
}

case "${1:-test}" in
    up)   prepare && install_binaries && start_containerd && import_images ;;
    test) prepare && install_binaries && start_containerd && import_images && do_init && start_kubelet_and_verify ;;
    down) docker rm -f dk-kubeadm >/dev/null 2>&1; docker volume rm dk-kubeadm-vol >/dev/null 2>&1; echo "已清理" ;;
    *)    echo "用法: $0 [up|test|down]"; exit 1 ;;
esac
