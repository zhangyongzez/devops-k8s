#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
pull-k8s-images.py - 通过 registry API 下载 k8s 镜像

背景：测试环境 Docker daemon 被企业策略拦截，但 curl 可访问 registry.k8s.io
      （跟随重定向到 asia-east1）。本脚本用 Python urllib 完成同样的事。

输出：标准 OCI 镜像布局目录，可用 `ctr images import` 或 `skopeo` 导入。
"""

import argparse
import hashlib
import json
import os
import ssl
import sys
import io
import urllib.request
import urllib.error

REGISTRY = "registry.k8s.io"
ACCEPT = ", ".join([
    "application/vnd.docker.distribution.manifest.v2+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.oci.image.index.v1+json",
])

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE


def http_get(url, accept=None, binary=False):
    req = urllib.request.Request(url)
    if accept:
        req.add_header("Accept", accept)
    req.add_header("User-Agent", "dk-pull/1.0")
    with urllib.request.urlopen(req, context=CTX, timeout=120) as resp:
        data = resp.read()
    return data if binary else data.decode("utf-8", "replace")


def get_manifest_raw(repo, ref, arch):
    """返回 (原始字节, 解析后的 dict)"""
    url = f"https://{REGISTRY}/v2/{repo}/manifests/{ref}"
    raw = http_get(url, ACCEPT)
    m = json.loads(raw)

    if "manifests" in m:  # 多架构索引，选目标架构
        for item in m["manifests"]:
            p = item.get("platform", {})
            if p.get("architecture") == arch and p.get("os") == "linux":
                return get_manifest_raw(repo, item["digest"], arch)
        raise RuntimeError(f"未找到 {arch} 架构")

    return raw.encode("utf-8"), m


def get_manifest(repo, ref, arch):
    return get_manifest_raw(repo, ref, arch)[1]


def download_blob(repo, digest, dest):
    if os.path.exists(dest) and os.path.getsize(dest) > 0:
        return os.path.getsize(dest)
    url = f"https://{REGISTRY}/v2/{repo}/blobs/{digest}"
    data = http_get(url, binary=True)
    actual = "sha256:" + hashlib.sha256(data).hexdigest()
    if actual != digest:
        raise RuntimeError(f"校验失败 {digest[:19]}... 实际 {actual[:19]}...")
    with open(dest, "wb") as f:
        f.write(data)
    return len(data)


def pull(repo, tag, outdir, arch):
    print(f">>> {repo}:{tag}")
    manifest_bytes, manifest = get_manifest_raw(repo, tag, arch)

    config_digest = manifest["config"]["digest"]
    layer_digests = [l["digest"] for l in manifest["layers"]]

    img_dir = os.path.join(outdir, repo.replace("/", "_") + "_" + tag)
    blob_dir = os.path.join(img_dir, "blobs", "sha256")
    os.makedirs(blob_dir, exist_ok=True)

    total = 0
    for d in [config_digest] + layer_digests:
        sha = d.split(":")[1]
        dest = os.path.join(blob_dir, sha)
        size = download_blob(repo, d, dest)
        total += size
        print(f"    {d[:19]}...  {size/1024/1024:.1f} MB")

    # 保存原始 manifest 字节，digest 必须基于原始内容计算
    manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()
    manifest_path = os.path.join(blob_dir, manifest_sha)
    with open(manifest_path, "wb") as f:
        f.write(manifest_bytes)

    index = {
        "schemaVersion": 2,
        "manifests": [{
            "mediaType": manifest.get("mediaType", "application/vnd.docker.distribution.manifest.v2+json"),
            "digest": "sha256:" + manifest_sha,
            "size": len(manifest_bytes),
            "annotations": {
                "org.opencontainers.image.ref.name": f"{REGISTRY}/{repo}:{tag}",
                "io.containerd.image.name": f"{REGISTRY}/{repo}:{tag}",
            },
        }],
    }
    with open(os.path.join(img_dir, "index.json"), "w") as f:
        json.dump(index, f, indent=2)
    with open(os.path.join(img_dir, "oci-layout"), "w") as f:
        json.dump({"imageLayoutVersion": "1.0.0"}, f)

    # 额外生成 docker-archive 格式（docker load / ctr import 都能吃）
    _write_docker_archive(repo, tag, img_dir, blob_dir, manifest, config_digest)

    print(f"  ✓ {repo}:{tag}  共 {total/1024/1024:.1f} MB")
    return img_dir


def _write_docker_archive(repo, tag, img_dir, blob_dir, manifest, config_digest):
    """生成 docker save 格式的 tar：manifest.json + 各层 + config"""
    import tarfile
    import shutil

    tag_ref = f"{REGISTRY}/{repo}:{tag}"
    archive_path = os.path.join(img_dir, "image.tar")
    if os.path.exists(archive_path):
        return

    config_sha = config_digest.split(":")[1]
    config_path = os.path.join(blob_dir, config_sha)
    with open(config_path) as f:
        config = json.load(f)
    diff_ids = config.get("rootfs", {}).get("diff_ids", [])

    layer_files = []
    for i, layer in enumerate(manifest["layers"]):
        src = os.path.join(blob_dir, layer["digest"].split(":")[1])
        # docker archive 里层用 <sha>.tar（无压缩），这里直接用 blob 内容
        layer_name = f"{layer['digest'].split(':')[1]}.tar"
        layer_files.append(layer_name)

    # manifest.json 描述
    m = [{
        "Config": config_sha + ".json",
        "RepoTags": [tag_ref],
        "Layers": layer_files,
    }]

    tmp_manifest = os.path.join(img_dir, "manifest.json")
    with open(tmp_manifest, "w") as f:
        json.dump(m, f)

    tmp_config = os.path.join(img_dir, config_sha + ".json")
    if not os.path.exists(tmp_config):
        shutil.copy(config_path, tmp_config)

    with tarfile.open(archive_path, "w") as tf:
        tf.add(tmp_manifest, arcname="manifest.json")
        tf.add(tmp_config, arcname=config_sha + ".json")
        for layer_name, layer in zip(layer_files, manifest["layers"]):
            src = os.path.join(blob_dir, layer["digest"].split(":")[1])
            tf.add(src, arcname=layer_name)

    # 清理临时文件
    for f in (tmp_manifest, tmp_config):
        try:
            os.remove(f)
        except OSError:
            pass


def main():
    # Windows 控制台编码兼容
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", default="v1.31.4")
    ap.add_argument("--out", default="./offline/k8s-images")
    ap.add_argument("--arch", default="amd64")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()

    images = [
        (f"kube-apiserver", args.version),
        (f"kube-controller-manager", args.version),
        (f"kube-scheduler", args.version),
        (f"kube-proxy", args.version),
        (f"coredns/coredns", "v1.11.3"),
        (f"pause", "3.10"),
        (f"etcd", "3.5.15-0"),
    ]

    if args.list:
        for r, t in images:
            print(f"{REGISTRY}/{r}:{t}")
        return 0

    os.makedirs(args.out, exist_ok=True)
    print(f"下载 kubeadm 镜像  版本={args.version}  架构={args.arch}")
    print(f"输出: {args.out}\n")

    ok = fail = 0
    for repo, tag in images:
        try:
            pull(repo, tag, args.out, args.arch)
            ok += 1
        except Exception as e:
            print(f"  ✗ 失败: {e}")
            fail += 1

    print(f"\n完成: {ok} 成功, {fail} 失败")
    return 0 if fail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
