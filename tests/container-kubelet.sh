#!/bin/bash
# 在容器内启动 kubelet 并验证集群
pkill -f kubelet 2>/dev/null
sleep 2

nohup kubelet \
    --kubeconfig=/etc/kubernetes/kubelet.conf \
    --bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf \
    --config=/var/lib/kubelet/config.yaml \
    --container-runtime-endpoint=unix:///run/containerd/containerd.sock \
    --pod-infra-container-image=registry.k8s.io/pause:3.10 \
    > /var/log/kubelet.log 2>&1 &

echo "  kubelet 已启动，等待 45s..."
sleep 45

echo ""
echo "=== 节点 ==="
kubectl --kubeconfig=/etc/kubernetes/super-admin.conf get nodes 2>&1 | head -3
echo ""
echo "=== 控制平面组件 ==="
kubectl --kubeconfig=/etc/kubernetes/super-admin.conf get pods -n kube-system 2>&1 | head -8
