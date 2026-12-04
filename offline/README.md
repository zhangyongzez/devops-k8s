# 离线安装包

本目录内容**不纳入版本控制**（体积约 957 MB，超出 GitHub 限制）。

## 需要的内容

| 引擎 | 文件 | 大小 |
|---|---|---|
| k3s | `k3s` | 78 MB |
| k3s | `k3s-airgap-images-amd64.tar` | 178 MB |
| kubeadm | `bin/kubeadm` `bin/kubelet` `bin/kubectl` | 186 MB |
| kubeadm | `bin/containerd` `bin/containerd-shim-runc-v2` `bin/ctr` `bin/runc` | 111 MB |
| kubeadm | `bin/ip` `bin/conntrack` `bin/ethtool` `bin/iptables` | 1 MB |
| kubeadm | `k8s-images/*/image.tar` | 345 MB |

## 构建方法

在**能联网**的机器上执行（需要 curl、python3、tar）：

```bash
cd deploy-k8s

# 1. k3s 引擎（约 256 MB）
./scripts/build-offline.sh --arch amd64

# 2. kubeadm 引擎（约 530 MB，仅在需要 kubeadm 时）
python3 scripts/pull-k8s-binaries.py --version 1.31.4 --out ./offline/bin
python3 scripts/pull-k8s-images.py --version v1.31.4 --out ./offline/k8s-images
```

构建完成后把整个 `offline/` 目录复制到目标服务器。

## 校验

```bash
sha256sum -c offline/MANIFEST
```

## 说明

- `build-offline.sh` 默认使用清华 TUNA 镜像源，可用 `--mirror` 指定其他源
- `pull-k8s-binaries.py` 使用阿里云镜像源（kubeadm/kubelet/kubectl 的 deb 包）
- `pull-k8s-images.py` 直接调用 registry.k8s.io 的 API 下载镜像，绕过 Docker 代理限制
- 所有下载都做了完整性校验，失败会明确报错
