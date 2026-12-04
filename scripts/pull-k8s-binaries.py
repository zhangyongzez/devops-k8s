# -*- coding: utf-8 -*-
"""
pull-k8s-binaries.py - 下载 kubeadm 所需二进制（通过阿里云镜像）

来源：
  kubeadm/kubelet/kubectl : mirrors.aliyun.com/kubernetes-new (deb)
  containerd              : github release (若不可达则提示手动放置)

用法：
  python pull-k8s-binaries.py --version 1.31.4 --out ./offline/bin
"""

import argparse
import os
import ssl
import subprocess
import sys
import tarfile
import urllib.request

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE

ALIYUN = "https://mirrors.aliyun.com/kubernetes-new/core/stable"


def download(url, dest):
    print(f"  下载 {url.split('/')[-1]} ...")
    req = urllib.request.Request(url)
    req.add_header("User-Agent", "Mozilla/5.0")
    with urllib.request.urlopen(req, context=CTX, timeout=300) as r:
        data = r.read()
    with open(dest, "wb") as f:
        f.write(data)
    print(f"    {len(data)/1024/1024:.1f} MB")
    return dest


def _read_ar_member(deb_path, want_prefix):
    """解析 ar 归档，返回指定前缀成员的内容（deb 的 data.tar.*）"""
    with open(deb_path, "rb") as f:
        magic = f.read(8)
        if magic != b"!<arch>" + bytes([10]):
            raise RuntimeError("不是合法的 deb（ar 格式）")
        while True:
            hdr = f.read(60)
            if len(hdr) < 60:
                return None
            name = hdr[0:16].decode("ascii", "replace").strip()
            size = int(hdr[48:58].decode("ascii", "replace").strip())
            data = f.read(size)
            if size % 2:
                f.read(1)
            if name.startswith(want_prefix):
                return name, data


def extract_deb_binary(deb_path, bin_name, out_dir):
    """从 deb 中提取二进制（纯 Python 实现，不依赖 dpkg-deb）"""
    import io

    try:
        found = _read_ar_member(deb_path, "data.tar")
    except Exception as e:
        print(f"    解析失败: {e}")
        return False

    if not found:
        print("    未找到 data.tar")
        return False

    name, data = found
    if name.endswith(".zst"):
        print("    data.tar.zst 需要 zstd 支持，跳过")
        return False

    dst = os.path.join(out_dir, bin_name)
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as tf:
            target = f"./usr/bin/{bin_name}"
            for m in tf.getmembers():
                if m.name.lstrip("./") == f"usr/bin/{bin_name}":
                    content = tf.extractfile(m).read()
                    with open(dst, "wb") as f:
                        f.write(content)
                    os.chmod(dst, 0o755)
                    return True
    except Exception as e:
        print(f"    解压失败: {e}")
        return False

    print(f"    未找到 usr/bin/{bin_name}")
    return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", default="1.31.4", help="k8s 版本，如 1.31.4")
    ap.add_argument("--out", default="./offline/bin")
    ap.add_argument("--arch", default="amd64")
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)
    minor = ".".join(args.version.split(".")[:2])

    print(f"下载 kubeadm 二进制 版本 {args.version} 架构 {args.arch}")
    print(f"输出: {args.out}\n")

    # 1. deb 包
    for name in ["kubeadm", "kubelet", "kubectl"]:
        deb = os.path.join(args.out, f"{name}_{args.version}-1.1_{args.arch}.deb")
        url = f"{ALIYUN}/v{minor}/deb/{args.arch}/{name}_{args.version}-1.1_{args.arch}.deb"

        if os.path.exists(deb):
            print(f"{name}: 已存在")
        else:
            try:
                download(url, deb)
            except Exception as e:
                print(f"  ✗ 下载失败: {e}")
                continue

        if extract_deb_binary(deb, name, args.out):
            print(f"  ✓ {name} 提取完成")
        else:
            print(f"  ! {name} 需要手动解压: dpkg-deb -x {deb} /tmp && cp /tmp/usr/bin/{name} {args.out}/")

    # 2. containerd
    ctr_path = os.path.join(args.out, "containerd")
    if not os.path.exists(ctr_path):
        print("\ncontainerd 需要单独获取：")
        print("  方式1（有 Docker）: docker pull containerd/containerd:1.7.22")
        print("  方式2（离线机器）: 从已有 containerd 的机器复制")
        print(f"  放到: {ctr_path}")
        print("\n  检测本机 containerd:")
        if os.path.exists("/usr/bin/containerd"):
            subprocess.run(["cp", "/usr/bin/containerd", ctr_path])
            print("  ✓ 已从本机复制")

    print(f"\n完成。输出目录: {args.out}")
    for f in sorted(os.listdir(args.out)):
        if not f.startswith("."):
            p = os.path.join(args.out, f)
            if os.path.isfile(p):
                print(f"  {f:40s} {os.path.getsize(p)/1024/1024:8.1f} MB")


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    main()
