#!/usr/bin/env bash
# =============================================================================
# runtime/kubeadm.sh - Kubeadm 引擎实现
#
# 与 k3s 的差异：
#   k3s     : 单二进制，containerd/CNI/etcd 全内置
#   kubeadm : 只负责引导控制平面，需自备 kubelet/containerd/CNI/镜像
#
# 依赖（离线包需提供）：
#   - kubeadm / kubelet / kubectl 二进制
#   - containerd 二进制 + runc
#   - CNI 插件（flannel / calico）
#   - k8s 系统镜像（通过 pull-k8s-images.py 下载）
#
# 函数签名与 k3s.sh 完全一致，由 runtime.sh 分发。
# =============================================================================

# -----------------------------------------------------------------------------
# 常量
# -----------------------------------------------------------------------------
KUBE_BIN_DIR="/usr/local/bin"
KUBE_CONF_DIR="/etc/kubernetes"
KUBE_ADMIN_CONF="/etc/kubernetes/admin.conf"
KUBE_KUBECONFIG="/root/.kube/config"
CONTAINERD_CONF="/etc/containerd/config.toml"

# 判断是否已初始化
_kubeadm_initialized() {
    local node="$1"
    remote_exec_capture "$node" "test -f ${KUBE_ADMIN_CONF} && echo yes"
    [ "$RET" = "yes" ]
}

# -----------------------------------------------------------------------------
# 准备运行时：kubelet + containerd + 镜像
# -----------------------------------------------------------------------------
rt_kubeadm_prepare() {
    local node="$1"
    log_info "[${node}] 准备 kubeadm 运行时"

    # 已就绪则跳过
    remote_exec_capture "$node" "command -v kubelet >/dev/null && command -v containerd >/dev/null && echo yes"
    if [ "$RET" = "yes" ]; then
        log_info "[${node}] 运行时已就绪，跳过"
        return 0
    fi

    local offdir="${CFG[offline_dir]}"

    # ---- 1. 安装二进制 ----
    if [ "${CFG[offline]}" = "1" ]; then
        local missing=()
        local b
        for b in kubeadm kubelet kubectl containerd; do
            [ -f "${offdir}/bin/${b}" ] || missing+=("$b")
        done
        if [ ${#missing[@]} -gt 0 ]; then
            die_with_hint "[${node}] 离线包缺少二进制: ${missing[*]}" \
                "执行 scripts/pull-k8s-binaries.sh 下载，或手动放入 ${offdir}/bin/"
        fi

        local bin
        for bin in kubeadm kubelet kubectl; do
            if [ "$node" = "local" ]; then
                install -m 755 "${offdir}/bin/${bin}" "${KUBE_BIN_DIR}/${bin}"
            else
                remote_copy "$node" "${offdir}/bin/${bin}" "/tmp/${bin}.$$" || return 1
                remote_exec "$node" "install -m 755 /tmp/${bin}.$$ ${KUBE_BIN_DIR}/${bin} && rm -f /tmp/${bin}.$$" || return 1
            fi
        done

        # containerd
        if [ "$node" = "local" ]; then
            install -m 755 "${offdir}/bin/containerd" "${KUBE_BIN_DIR}/containerd"
            install -m 755 "${offdir}/bin/containerd" "${KUBE_BIN_DIR}/containerd-shim-runc-v2" 2>/dev/null || true
        else
            remote_copy "$node" "${offdir}/bin/containerd" "/tmp/containerd.$$" || return 1
            remote_exec "$node" "install -m 755 /tmp/containerd.$$ ${KUBE_BIN_DIR}/containerd && rm -f /tmp/containerd.$$" || return 1
        fi
    else
        log_info "[${node}] 在线安装 kubeadm（需外网）"
        remote_exec "$node" "curl -fsSL https://mirrors.aliyun.com/kubernetes-new/core/stable/v${CFG[version]%.*}/deb/amd64/kubeadm_${CFG[version]}_amd64.deb -o /tmp/kubeadm.deb && dpkg -i /tmp/kubeadm.deb" || {
            die_with_hint "[${node}] kubeadm 在线安装失败" "检查外网或改用 --offline"
        }
    fi

    # ---- 2. containerd 配置 ----
    _kubeadm_configure_containerd "$node"

    # ---- 3. 启动 containerd ----
    _kubeadm_start_containerd "$node" || return 1

    # ---- 4. 导入镜像 ----
    _kubeadm_load_images "$node" || return 1

    # ---- 5. kubelet 服务 ----
    _kubeadm_setup_kubelet_service "$node"

    log_ok "[${node}] 运行时就绪"
    return 0
}

_kubeadm_configure_containerd() {
    local node="$1"
    log_info "[${node}] 配置 containerd"

    remote_exec "$node" "mkdir -p /etc/containerd /var/lib/containerd" || return 1

    # 生成默认配置后调整 SystemdCgroup 与镜像仓库
    local conf
    conf='version = 2
root = "/var/lib/containerd"
state = "/run/containerd"
[plugins."io.containerd.grpc.v1.cri"]
  sandbox_image = "registry.k8s.io/pause:3.10"
  [plugins."io.containerd.grpc.v1.cri".containerd]
    snapshotter = "overlayfs"
  [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc]
    runtime_type = "io.containerd.runc.v2"
    [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options]
      SystemdCgroup = false
  [plugins."io.containerd.grpc.v1.cri".registry]
    [plugins."io.containerd.grpc.v1.cri".registry.mirrors]'

    # 镜像加速
    local mirror
    mirror="$(echo "${CFG[registry_mirror]}" | cut -d, -f1)"
    if [ -n "$mirror" ]; then
        conf="${conf}
      [plugins.\"io.containerd.grpc.v1.cri\".registry.mirrors.\"docker.io\"]
        endpoint = [\"${mirror}\"]"
    fi

    remote_exec "$node" "printf '%s\n' '${conf}' > ${CONTAINERD_CONF}" || return 1
    return 0
}

_kubeadm_start_containerd() {
    local node="$1"
    if remote_exec_capture "$node" "[ -d /run/systemd/system ] && echo yes"; [ "$RET" = "yes" ]; then
        remote_exec "$node" "cat > /etc/systemd/system/containerd.service <<'EOF'
[Unit]
Description=containerd container runtime
After=network.target

[Service]
ExecStartPre=-/sbin/modprobe overlay
ExecStart=/usr/local/bin/containerd
Restart=always
RestartSec=5
Delegate=yes
KillMode=process
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload && systemctl enable --now containerd" || return 1
    else
        remote_exec "$node" "nohup /usr/local/bin/containerd > /var/log/containerd.log 2>&1 & echo \$! > /var/run/containerd.pid" || return 1
    fi

    # 等待 containerd 就绪
    local waited=0
    while [ $waited -lt 30 ]; do
        remote_exec_capture "$node" "test -S /run/containerd/containerd.sock && echo yes"
        [ "$RET" = "yes" ] && return 0
        sleep 2
        waited=$((waited + 2))
    done
    log_error "[${node}] containerd 启动超时"
    return 1
}

_kubeadm_load_images() {
    local node="$1"
    local imgdir="${CFG[offline_dir]}/k8s-images"

    [ -d "$imgdir" ] || {
        log_warn "[${node}] 未找到镜像目录 ${imgdir}，跳过"
        return 0
    }

    log_info "[${node}] 导入 k8s 系统镜像"

    # 优先用 image.tar（docker-archive 格式），ctr 可直接导入
    local d count=0
    for d in "$imgdir"/*/; do
        [ -d "$d" ] || continue
        local tar="${d}image.tar"
        [ -f "$tar" ] || continue

        if [ "$node" = "local" ]; then
            ctr -n k8s.io images import "$tar" >/dev/null 2>&1 && count=$((count + 1))
        else
            remote_copy "$node" "$tar" "/tmp/img-$$.tar" >/dev/null 2>&1 || continue
            remote_exec "$node" "ctr -n k8s.io images import /tmp/img-$$.tar" >/dev/null 2>&1 && count=$((count + 1))
            remote_exec "$node" "rm -f /tmp/img-$$.tar" >/dev/null 2>&1
        fi
    done

    # 校验关键镜像
    if [ "$count" -gt 0 ]; then
        log_info "[${node}] 已导入 ${count} 个镜像"
        remote_exec_capture "$node" "ctr -n k8s.io images ls 2>/dev/null | grep -c 'kube-apiserver\|pause\|etcd'" || true
        log_debug "[${node}] 镜像数: ${RET:-0}"
    else
        log_warn "[${node}] 未导入任何镜像，集群可能无法启动"
    fi
    return 0
}

_kubeadm_setup_kubelet_service() {
    local node="$1"
    # kubelet 需要 kubeadm 生成配置后才能启动，这里只准备 systemd unit
    if remote_exec_capture "$node" "[ -d /run/systemd/system ] && echo yes"; [ "$RET" = "yes" ]; then
        remote_exec "$node" "cat > /etc/systemd/system/kubelet.service <<'EOF'
[Unit]
Description=kubelet: The Kubernetes Node Agent
After=network-online.target

[Service]
ExecStart=/usr/local/bin/kubelet
Restart=always
StartLimitInterval=0
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload && systemctl enable kubelet" 2>/dev/null || true
    fi
}

# -----------------------------------------------------------------------------
# 控制平面初始化
# -----------------------------------------------------------------------------
rt_kubeadm_server_init() {
    local node="$1"
    log_info "[${node}] 初始化控制平面（kubeadm init）"

    if _kubeadm_initialized "$node"; then
        log_info "[${node}] 控制平面已初始化，跳过"
        return 0
    fi

    # 生成 kubeadm 配置
    local extra_args=""
    [ -n "${CFG[node_ip]:-}" ] && extra_args="$extra_args --apiserver-advertise-address=${CFG[node_ip]}"
    [ -n "${CFG[tls_san]:-}" ] && extra_args="$extra_args --apiserver-cert-extra-sans=${CFG[tls_san]}"

    local conf
    conf="apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: \"${CFG[node_ip]:-}\"
  bindPort: ${CFG[api_port]}
bootstrapTokens:
  - token: \"$(echo "${CFG[token]:-abcdef.0123456789abcdef}" | sed 's/^K10.*$/abcdef.0123456789abcdef/')\"
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: v${CFG[version]%%+*}
networking:
  podSubnet: \"${CFG[pod_cidr]}\"
  serviceSubnet: \"${CFG[service_cidr]}\"
  dnsDomain: cluster.local
controlPlaneEndpoint: \"${CFG[node_ip]:-}:${CFG[api_port]}\"
apiServer:
  certSANs: [\"${CFG[tls_san]:-}\"]
---
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cgroupDriver: systemd"

    remote_exec "$node" "mkdir -p ${KUBE_CONF_DIR} && printf '%s\n' '${conf}' > ${KUBE_CONF_DIR}/kubeadm-config.yaml" || return 1

    # 执行 init
    local rc=0
    if [ "$node" = "local" ]; then
        kubeadm init --config="${KUBE_CONF_DIR}/kubeadm-config.yaml" --skip-phases=addon/kube-proxy 2>&1 | \
            while IFS= read -r l; do log_debug "  │ $l"; done || rc=1
    else
        remote_exec "$node" "kubeadm init --config=${KUBE_CONF_DIR}/kubeadm-config.yaml --skip-phases=addon/kube-proxy" 2>&1 | \
            while IFS= read -r l; do log_debug "  │ $l"; done || rc=1
    fi

    if [ $rc -ne 0 ] && [ "$DK_DRY_RUN" != "1" ]; then
        log_error "[${node}] kubeadm init 失败"
        remote_exec "$node" "journalctl -u kubelet -n 30 --no-pager 2>/dev/null || tail -30 /var/log/kubelet.log 2>/dev/null" 2>&1 | \
            while IFS= read -r l; do log_debug "  │ $l"; done
        return 1
    fi

    # 配置 kubectl
    remote_exec "$node" "mkdir -p /root/.kube && cp -f ${KUBE_ADMIN_CONF} ${KUBE_KUBECONFIG} && chmod 600 ${KUBE_KUBECONFIG}" || true

    # 安装 CNI
    _kubeadm_install_cni "$node"

    log_ok "[${node}] 控制平面就绪"
    return 0
}

_kubeadm_install_cni() {
    local node="$1"
    log_info "[${node}] 安装 CNI 插件（${CFG[cni]}）"

    case "${CFG[cni]}" in
        flannel)
            # 离线场景应使用本地清单
            local cni_manifest="${DK_MANIFEST_DIR}/cni/flannel.yaml"
            if [ -f "$cni_manifest" ]; then
                rt_kubeadm_kubectl "$node" "apply -f ${cni_manifest}" 2>/dev/null || \
                    log_warn "[${node}] flannel 清单应用失败（可稍后手动安装）"
            else
                log_warn "[${node}] 未找到 ${cni_manifest}，请手动安装 CNI"
            fi
            ;;
        *)
            log_warn "[${node}] CNI ${CFG[cni]} 未内置，请手动安装"
            ;;
    esac
}

# -----------------------------------------------------------------------------
# 节点加入
# -----------------------------------------------------------------------------
rt_kubeadm_agent_join() {
    local node="$1" server_url="$2" token="$3"
    log_info "[${node}] 加入集群（kubeadm join）"

    # 幂等
    remote_exec_capture "$node" "test -f /etc/kubernetes/kubelet.conf && echo yes"
    if [ "$RET" = "yes" ]; then
        log_info "[${node}] 已加入集群，跳过"
        return 0
    fi

    local host="${server_url#*://}"
    host="${host%%:*}"
    local port="${server_url##*:}"

    local args="--token ${token} --discovery-token-unsafe-skip-ca-verification"
    if [ -n "${CFG[node_ip]:-}" ]; then
        args="$args --node-name ${node_ip}"
    fi

    if [ "$node" = "local" ]; then
        kubeadm join "${host}:${port}" $args 2>&1 | while IFS= read -r l; do log_debug "  │ $l"; done
    else
        remote_exec "$node" "kubeadm join ${host}:${port} ${args}" 2>&1 | while IFS= read -r l; do log_debug "  │ $l"; done
    fi

    log_ok "[${node}] 加入请求已提交"
    return 0
}

rt_kubeadm_server_join() {
    local node="$1" server_url="$2" token="$3"
    log_info "[${node}] 作为控制平面加入（kubeadm join --control-plane）"
    local host="${server_url#*://}"
    host="${host%%:*}"
    local port="${server_url##*:}"
    remote_exec "$node" "kubeadm join ${host}:${port} --token ${token} --control-plane --discovery-token-unsafe-skip-ca-verification --certificate-key \$(kubeadm init phase upload-certs --upload-certs 2>/dev/null | tail -1)" 2>&1 | \
        while IFS= read -r l; do log_debug "  │ $l"; done
    return 0
}

# -----------------------------------------------------------------------------
# 状态
# -----------------------------------------------------------------------------
rt_kubeadm_is_installed() {
    local node="$1"
    remote_exec_capture "$node" "test -f ${KUBE_ADMIN_CONF} && echo yes"
    [ "$RET" = "yes" ]
}

rt_kubeadm_kubeconfig() {
    printf '%s' "$KUBE_ADMIN_CONF"
}

rt_kubeadm_get_token() {
    local node="$1"
    remote_exec_capture "$node" "kubeadm token list 2>/dev/null | awk 'NR==2 {print \$1}'"
    printf '%s' "$RET"
}

rt_kubeadm_get_agent_token() {
    local node="$1"
    # kubeadm 的 token 格式是 [a-z0-9]{6}.[a-z0-9]{16}
    remote_exec_capture "$node" "kubeadm token create --print-join-command 2>/dev/null | awk '{print \$5}'"
    printf '%s' "$RET"
}

rt_kubeadm_kubectl() {
    local node="$1"; shift
    remote_exec "$node" "kubectl --kubeconfig ${KUBE_ADMIN_CONF} $*"
}

rt_kubeadm_wait_ready() {
    local node="$1" timeout="${2:-300}"
    local elapsed=0
    log_info "[${node}] 等待节点 Ready（超时 ${timeout}s）"

    while [ $elapsed -lt "$timeout" ]; do
        remote_exec_capture "$node" "kubectl --kubeconfig ${KUBE_ADMIN_CONF} get nodes --no-headers 2>/dev/null | grep -c Ready"
        if [ "${RET:-0}" -gt 0 ]; then
            log_ok "[${node}] 节点已 Ready（${elapsed}s）"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    log_error "[${node}] 等待 Ready 超时"
    return 1
}

# -----------------------------------------------------------------------------
# 服务控制
# -----------------------------------------------------------------------------
rt_kubeadm_service_stop() {
    local node="$1"
    if remote_exec_capture "$node" "[ -d /run/systemd/system ] && echo yes"; [ "$RET" = "yes" ]; then
        remote_exec "$node" "systemctl stop kubelet containerd 2>/dev/null; systemctl disable kubelet containerd 2>/dev/null; true"
    else
        remote_exec "$node" "pkill -f kubelet 2>/dev/null; pkill -f containerd 2>/dev/null; true"
    fi
}

rt_kubeadm_service_start() {
    local node="$1"
    if remote_exec_capture "$node" "[ -d /run/systemd/system ] && echo yes"; [ "$RET" = "yes" ]; then
        remote_exec "$node" "systemctl start containerd kubelet 2>/dev/null"
    fi
}

# -----------------------------------------------------------------------------
# 卸载
# -----------------------------------------------------------------------------
rt_kubeadm_uninstall() {
    local node="$1" keep_data="${2:-0}"
    log_info "[${node}] 卸载 kubeadm 集群"

    if remote_exec_capture "$node" "command -v kubeadm >/dev/null && echo yes"; [ "$RET" = "yes" ]; then
        remote_exec "$node" "kubeadm reset -f --cri-socket unix:///run/containerd/containerd.sock 2>/dev/null || true"
    fi

    rt_kubeadm_service_stop "$node"

    remote_exec "$node" "rm -rf ${KUBE_CONF_DIR} /root/.kube /var/lib/kubelet /etc/cni/net.d 2>/dev/null || true"
    if [ "$keep_data" != "1" ]; then
        remote_exec "$node" "rm -rf /var/lib/containerd /var/lib/etcd 2>/dev/null || true"
    fi
    remote_exec "$node" "rm -f ${KUBE_BIN_DIR}/kubeadm ${KUBE_BIN_DIR}/kubelet ${KUBE_BIN_DIR}/kubectl /etc/systemd/system/kubelet.service /etc/systemd/system/containerd.service 2>/dev/null || true"
    remote_exec "$node" "systemctl daemon-reload 2>/dev/null || true"

    log_ok "[${node}] 卸载完成"
    return 0
}

# -----------------------------------------------------------------------------
# 备份
# -----------------------------------------------------------------------------
rt_kubeadm_backup() {
    local node="$1" out="$2"
    log_info "[${node}] 备份 etcd"
    remote_exec "$node" "ETCDCTL_API=3 etcdctl \
        --endpoints=https://127.0.0.1:2379 \
        --cacert=/etc/kubernetes/pki/etcd/ca.crt \
        --cert=/etc/kubernetes/pki/etcd/server.crt \
        --key=/etc/kubernetes/pki/etcd/server.key \
        snapshot save ${out}" 2>/dev/null || {
        log_warn "[${node}] etcdctl 不可用，改为打包配置目录"
        remote_exec "$node" "tar -czf ${out} -C /etc/kubernetes . 2>/dev/null"
    }
    return 0
}
