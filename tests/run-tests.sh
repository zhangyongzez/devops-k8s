
#!/usr/bin/env bash
# =============================================================================
# tests/run-tests.sh - 单元测试（零依赖，纯 bash）
# 用法：bash tests/run-tests.sh [--verbose]
# =============================================================================

cd "$(dirname "$0")/.." || exit 1

DK_ROOT="$(pwd)"
export DK_ROOT
# shellcheck source=lib/common.sh
source lib/common.sh
# shellcheck source=lib/yaml.sh
source lib/yaml.sh
# shellcheck source=lib/config.sh
source lib/config.sh

DK_LOG_LEVEL=0
PASS=0
FAIL=0
FAILED_NAMES=()

ok()   { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); printf '  \033[31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; }
group() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# assert_eq <name> <expected> <actual>
assert_eq() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "期望 [$2]，实际 [$3]"; fi
}

assert_true()  { if [ "$2" = "0" ]; then ok "$1"; else bad "$1" "期望成功，实际返回 $2"; fi; }
assert_false() { if [ "$2" != "0" ]; then ok "$1"; else bad "$1" "期望失败，实际成功"; fi; }

# =============================================================================
group "基础工具 (common.sh)"

assert_eq "trim 去空格" "abc" "$(trim '  abc  ')"
assert_eq "in_list 命中" "0" "$(in_list b 'a,b,c'; echo $?)"
assert_eq "in_list 未命中" "1" "$(in_list z 'a,b,c'; echo $?)"
assert_eq "is_ipv4 合法" "0" "$(is_ipv4 10.0.0.1; echo $?)"
assert_eq "is_ipv4 非法" "1" "$(is_ipv4 10.0.0.256; echo $?)"
assert_eq "is_cidr 合法" "0" "$(is_cidr 10.0.0.0/16; echo $?)"
assert_eq "is_cidr 非法" "1" "$(is_cidr 10.0.0.0/33; echo $?)"
assert_eq "ip_to_int" "167772161" "$(ip_to_int 10.0.0.1)"
assert_eq "cidr_overlap 重叠" "0" "$(cidr_overlap 10.0.0.0/16 10.0.1.0/24; echo $?)"
assert_eq "cidr_overlap 不重叠" "1" "$(cidr_overlap 10.0.0.0/16 10.1.0.0/16; echo $?)"

# 脱敏
secret_register "supersecret123"
assert_eq "redact 脱敏" "token=****** end" "$(redact 'token=supersecret123 end')"
assert_eq "redact 不误伤短值" "token=abc end" "$(redact 'token=abc end')"

# =============================================================================
group "YAML 解析 (yaml.sh)"

TMP=$(mktemp)
cat > "$TMP" <<'YAML'
name: test
num: 123
quoted: "hello world"
empty: ""
nested:
  a: 1
  b:
    c: deep
list:
  - one
  - two
maps:
  - ip: 1.1.1.1
    role: server
  - ip: 2.2.2.2
    role: agent
inline: [x, y, z]
inlinemap: { k: v, k2: v2 }
commented: value # 这是注释
hash: "a#b"
YAML

yaml_parse "$TMP" "$TMP.parsed" || bad "yaml_parse 执行失败"
yaml_load "$TMP.parsed"

assert_eq "标量" "test" "$(yaml_get name)"
assert_eq "数字" "123" "$(yaml_get num)"
assert_eq "引号字符串" "hello world" "$(yaml_get quoted)"
assert_eq "空字符串" "" "$(yaml_get empty)"
assert_eq "嵌套" "1" "$(yaml_get nested.a)"
assert_eq "深层嵌套" "deep" "$(yaml_get nested.b.c)"
assert_eq "列表长度" "2" "$(yaml_len list)"
assert_eq "列表项" "one" "$(yaml_get 'list[0]')"
assert_eq "map 列表长度" "2" "$(yaml_len maps)"
assert_eq "map 列表项" "1.1.1.1" "$(yaml_get 'maps[0].ip')"
assert_eq "map 列表项 role" "agent" "$(yaml_get 'maps[1].role')"
assert_eq "行内列表长度" "3" "$(yaml_len inline)"
assert_eq "行内列表项" "y" "$(yaml_get 'inline[1]')"
assert_eq "行内 map" "v" "$(yaml_get inlinemap.k)"
assert_eq "行尾注释被剥离" "value" "$(yaml_get commented)"
assert_eq "引号内 # 保留" "a#b" "$(yaml_get hash)"
assert_eq "默认值" "fallback" "$(yaml_get nonexistent fallback)"

# 错误处理
cat > "$TMP.bad" <<'YAML'
key: value
	tabbed: x
YAML
yaml_parse "$TMP.bad" "$TMP.bad.out" 2>/dev/null
assert_false "tab 缩进应报错" "$?"

rm -f "$TMP" "$TMP.parsed" "$TMP.bad" "$TMP.bad.out"

# =============================================================================
group "配置体系 (config.sh)"

config_set_defaults
assert_eq "默认 mode" "single" "${CFG[mode]}"
assert_eq "默认 engine" "k3s" "${CFG[engine]}"
assert_eq "默认离线优先" "1" "${CFG[offline]}"

config_load_file tests/fixture-cluster.yaml
assert_eq "配置文件覆盖 mode" "multi" "${CFG[mode]}"
assert_eq "配置文件 name" "prod-mes" "${CFG[cluster_name]}"
assert_eq "配置文件列表" "ingress,loadbalancer" "${CFG[disable_components]}"
assert_eq "配置文件节点数" "3" "$NODE_COUNT"
assert_eq "节点0 角色" "server" "${NODES[0.role]}"
assert_eq "节点2 IP" "10.12.8.153" "${NODES[2.ip]}"

# 环境变量优先级高于配置文件
DK_MODE=envmode config_apply_env
assert_eq "环境变量覆盖配置文件" "envmode" "${CFG[mode]}"

# 命令行最高优先级（模拟）
CFG[mode]="cli"
assert_eq "命令行覆盖" "cli" "${CFG[mode]}"

# 校验
config_set_defaults
config_validate
assert_true "默认配置校验通过" "$?"

CFG[pod_cidr]="10.96.0.0/12"   # 与 service_cidr 重叠
CFG[service_cidr]="10.96.0.0/12"
config_validate 2>/dev/null
assert_false "CIDR 重叠应校验失败" "$?"

# 指纹
config_set_defaults
FP1="$(config_fingerprint)"
CFG[pod_cidr]="10.200.0.0/16"
FP2="$(config_fingerprint)"
if [ "$FP1" != "$FP2" ]; then ok "配置变化导致指纹变化"; else bad "配置变化导致指纹变化" "指纹未变"; fi

FP3="$(config_fingerprint)"
assert_eq "相同配置指纹稳定" "$FP2" "$FP3"

# =============================================================================
printf '\n\033[1m========================================\033[0m\n'
if [ "$FAIL" -eq 0 ]; then
    printf '\033[32m全部通过：%d 项\033[0m\n' "$PASS"
else
    printf '\033[31m失败 %d 项，通过 %d 项\033[0m\n' "$FAIL" "$PASS"
    printf '失败用例：\n'
    printf '  - %s\n' "${FAILED_NAMES[@]}"
fi
printf '\033[1m========================================\033[0m\n'
[ "$FAIL" -eq 0 ]
