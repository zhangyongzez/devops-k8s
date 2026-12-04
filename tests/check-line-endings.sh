#!/usr/bin/env bash
# =============================================================================
# check-line-endings.sh - 检查所有脚本为 LF 行尾
#
# Windows 上编辑后容易变成 CRLF，导致 bash 在 Linux 上语法错误
# =============================================================================

cd "$(dirname "$0")/.." || exit 1

bad=0
while IFS= read -r f; do
    if grep -q $'\r' "$f" 2>/dev/null; then
        echo "✗ CRLF: $f"
        bad=$((bad + 1))
    fi
done < <(find . \( -name "*.sh" -o -name "*.yaml" -o -name "*.yml" \) | grep -v node_modules)

if [ "$bad" -eq 0 ]; then
    echo "✓ 所有文件均为 LF 行尾"
    exit 0
fi
echo ""
echo "修复方法:"
echo "  sed -i 's/\r\$//' <file>"
exit 1
