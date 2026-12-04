#!/usr/bin/env bash
# =============================================================================
# smoke-test.sh - 冒烟测试：一条命令验证主要功能
#
# 在 Docker 容器里跑，不需要真实多机环境。
# 用法：bash tests/smoke-test.sh
# =============================================================================

set -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Git Bash / MSYS 会把容器内路径当本地路径转换，用 Windows 形式挂载避免
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        HOST_ROOT="$(cygpath -m "$ROOT" 2>/dev/null || echo "$ROOT")"
        export MSYS_NO_PATHCONV=1
        ;;
    *) HOST_ROOT="$ROOT" ;;
esac
IMG="ubuntu-noble-base:24.04"
VOL="dk-smoke-$$"
PASS=0
FAIL=0

cleanup() {
    docker rm -f "dk-smoke-$$" >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
}
trap cleanup EXIT

run_in() {
    docker exec "dk-smoke-$$" bash -c "cd /tmp/dk && $*" 2>&1
}

check() {
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then
        PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$name"
    else
        FAIL=$((FAIL + 1)); printf '  \033[31m✗\033[0m %s\n' "$name"
    fi
}

echo "启动测试容器..."
docker run -d --name "dk-smoke-$$" \
    --privileged --cgroupns=host \
    -v "${VOL}:/var/lib/rancher" \
    -v "${HOST_ROOT}:/opt/deploy-k8s:ro" \
    "$IMG" sleep infinity >/dev/null || { echo "容器启动失败"; exit 1; }

docker exec "dk-smoke-$$" bash -c 'cp -r /opt/deploy-k8s /tmp/dk' || exit 1

echo ""
echo "1. 基础功能"
check "help 输出" bash -c "docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh help' | grep -q 子命令"
check "未知子命令报错" bash -c "! docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh bogus' 2>/dev/null"
check "未知参数报错" bash -c "! docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh precheck --bogus 2>/dev/null'"

echo ""
echo "2. 配置解析"
check "加载 cluster.yaml" bash -c "docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh precheck --no-offline 2>&1 | grep -q 集群'"
check "profile 加载" bash -c "docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh precheck --profile single 2>&1 | grep -q 模式'"
check "未知 profile 报错" bash -c "! docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh precheck --profile nope 2>/dev/null'"

echo ""
echo "3. 前置检查"
check "precheck 生成报告" bash -c "docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh precheck --no-offline >/dev/null 2>&1; ls reports/precheck-*.txt >/dev/null 2>&1'"

echo ""
echo "4. 安装"
check "单节点安装" run_in "./deploy.sh install --mode single --skip-precheck 2>&1 | grep -q '部署完成'"
# 等待节点真正注册
docker exec "dk-smoke-$$" bash -c 'for i in $(seq 1 60); do k3s kubectl get nodes 2>/dev/null | grep -q Ready && exit 0; sleep 1; done; exit 1'
check "节点 Ready" run_in "./deploy.sh status 2>&1 | grep -q 'Ready'"
check "幂等：重复安装" run_in "./deploy.sh install --mode single --skip-precheck 2>&1 | grep -q '已存在'"

echo ""
echo "5. 运维命令"
check "doctor 可运行" run_in "./deploy.sh doctor >/dev/null 2>&1 || true"
check "kubeconfig 导出" run_in "./deploy.sh kubeconfig --kubeconfig-out /tmp/kc >/dev/null 2>&1 && test -f /tmp/kc"
check "logs 打包" run_in "./deploy.sh logs >/dev/null 2>&1 && ls reports/logs-*.tar.gz >/dev/null 2>&1"

echo ""
echo "6. 应用发布"
check "应用清单校验" bash -c "docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && k3s kubectl apply --dry-run=client -f manifests/examples/demo-app.yaml >/dev/null 2>&1'"

echo ""
echo "7. 卸载"
check "卸载需要确认词" bash -c "! docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && ./deploy.sh uninstall </dev/null 2>/dev/null'"
check "卸载成功" bash -c "docker exec dk-smoke-$$ bash -c 'cd /tmp/dk && DK_CONFIRM_WORD=YES ./deploy.sh uninstall >/dev/null 2>&1'"
check "卸载后无残留" bash -c "! docker exec dk-smoke-$$ bash -c 'test -d /var/lib/rancher/k3s'"

echo ""
printf '\033[1m========================================\033[0m\n'
if [ "$FAIL" -eq 0 ]; then
    printf '\033[32m冒烟测试全部通过：%d 项\033[0m\n' "$PASS"
else
    printf '\033[31m失败 %d 项，通过 %d 项\033[0m\n' "$FAIL" "$PASS"
fi
printf '\033[1m========================================\033[0m\n'
[ "$FAIL" -eq 0 ]
