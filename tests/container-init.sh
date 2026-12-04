
#!/bin/bash
# 在容器内执行 kubeadm init（避免嵌套引号问题）
pkill -f kubelet 2>/dev/null
sleep 2
rm -rf /etc/kubernetes /var/lib/kubelet/* /var/lib/etcd/* /root/.kube /var/log/pods

MYIP=$(hostname -I | tr -d ' ' | awk '{print $1}')
echo "  节点 IP: $MYIP"

kubeadm init \
    --kubernetes-version v1.31.4 \
    --pod-network-cidr 10.244.0.0/16 \
    --apiserver-advertise-address "$MYIP" \
    --cri-socket unix:///run/containerd/containerd.sock \
    --skip-phases=addon/kube-proxy \
    --ignore-preflight-errors=FileExisting-iptables,FileExisting-crictl,FileExisting-tc,FileExisting-socat,SystemVerification \
    > /tmp/init.log 2>&1

rc=$?
echo "  kubeadm init rc=$rc"

if [ -f /etc/kubernetes/admin.conf ]; then
    echo "  ✓ admin.conf 已生成"
    grep "server:" /etc/kubernetes/admin.conf | sed 's/^/  /'
else
    echo "  ✗ admin.conf 未生成，错误："
    tail -10 /tmp/init.log | sed 's/^/    /'
fi
