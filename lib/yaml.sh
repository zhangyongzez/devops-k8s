#!/usr/bin/env bash
# =============================================================================
# yaml.sh - 零依赖 YAML 子集解析器
#
# 支持的语法（覆盖本项目配置所需）：
#   key: value
#   key:                      # 嵌套 map
#     nested: value
#   key: [a, b, c]            # 行内列表
#   key: []                   # 空列表
#   key:                      # 块列表
#     - item
#     - ip: 1.2.3.4           # 列表中的 map
#       role: server
#   # 注释
#   引号字符串 "..." / '...'
#
# 不支持（明确不用）：锚点、多行块标量 |/>、复杂键、tab 缩进。
# 遇到不支持语法会报错而不是静默出错。
#
# 输出格式：扁平的 path<TAB>value
#   nodes[0].ip      10.0.0.1
#   nodes.__len      2
#   components.disable[0]  ingress
# =============================================================================

if [ -n "${__DK_YAML_SH:-}" ]; then return 0; fi
__DK_YAML_SH=1

# -----------------------------------------------------------------------------
# yaml_parse <file> <outfile>
# -----------------------------------------------------------------------------
yaml_parse() {
    local infile="$1" outfile="$2"
    [ -f "$infile" ] || { log_error "配置文件不存在: $infile"; return 1; }

    awk '
    # ---- 工具函数 ----
    function trim(s) {
        sub(/^[ \t]+/, "", s)
        sub(/[ \t]+$/, "", s)
        return s
    }

    # 去掉行尾注释（引号内的 # 不算）
    function strip_comment(s,   i, c, q, out) {
        out = ""
        q = ""
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (q != "") {
                out = out c
                if (c == q) q = ""
            } else if (c == "\"" || c == "\047") {
                q = c
                out = out c
            } else if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t]/)) {
                break
            } else {
                out = out c
            }
        }
        return out
    }

    function unquote(s) {
        s = trim(s)
        if (length(s) >= 2) {
            if ((substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"") ||
                (substr(s, 1, 1) == "\047" && substr(s, length(s), 1) == "\047")) {
                return substr(s, 2, length(s) - 2)
            }
        }
        return s
    }

    function emit(path, val) {
        gsub(/\t/, " ", val)
        print path "\t" val
    }

    # 行内列表 [a, b, c]
    function emit_inline_list(path, raw,   n, i, parts, item, cnt, v) {
        item = trim(raw)
        sub(/^\[/, "", item)
        sub(/\]$/, "", item)
        if (trim(item) == "") { list_len[path] = 0; return }
        cnt = split(item, parts, ",")
        n = 0
        for (i = 1; i <= cnt; i++) {
            v = unquote(trim(parts[i]))
            if (v == "") continue
            emit(path "[" n "]", v)
            n++
        }
        list_len[path] = n
    }

    # 行内 map {a: b, c: d}
    function emit_inline_map(path, raw,   inner, n, i, parts, q, kk, vv) {
        inner = trim(raw)
        sub(/^\{/, "", inner)
        sub(/\}$/, "", inner)
        n = split(inner, parts, ",")
        for (i = 1; i <= n; i++) {
            q = index(parts[i], ":")
            if (q > 0) {
                kk = trim(substr(parts[i], 1, q - 1))
                vv = trim(substr(parts[i], q + 1))
                if (kk != "") emit(path "." kk, unquote(vv))
            }
        }
    }

    # ---- 栈 ----
    # frame_child[i] = 该容器"子键允许的最小缩进"
    # 处理一行缩进为 ind 时，弹出所有 frame_child > ind 的帧
    function push(child_min, path) {
        frame_n++
        frame_child[frame_n] = child_min
        frame_path[frame_n] = path
    }
    function pop_deeper(ind) {
        while (frame_n > 0 && frame_child[frame_n] > ind) frame_n--
    }
    function cur_path() {
        return (frame_n > 0) ? frame_path[frame_n] : ""
    }
    function join_path(base, key) {
        return (base == "") ? key : base "." key
    }

    BEGIN { frame_n = 0; line_no = 0; err = 0 }

    {
        line_no++
        line = $0
        sub(/\r$/, "", line)

        if (line ~ /^[ \t]*#/) next
        line = strip_comment(line)
        if (trim(line) == "") next

        if (line ~ /^\t/) {
            printf("第 %d 行：YAML 不允许使用 tab 缩进\n", line_no) > "/dev/stderr"
            err = 1; exit 1
        }

        indent = match(line, /[^ ]/) - 1
        if (indent < 0) indent = 0
        content = trim(substr(line, indent + 1))

        # ================= 列表项 =================
        if (content ~ /^-([ \t]|$)/) {
            rest = trim(substr(content, 2))
            pop_deeper(indent)

            if (frame_n == 0) {
                printf("第 %d 行：列表项没有父级 key\n", line_no) > "/dev/stderr"
                err = 1; exit 1
            }
            list_path = frame_path[frame_n]
            if (!(list_path in list_count)) list_count[list_path] = 0
            idx = list_count[list_path]++
            item_path = list_path "[" idx "]"
            list_len[list_path] = idx + 1

            # "- " 占两列，key 从 indent+2 开始
            key_col = indent + 2

            if (rest == "") {
                push(key_col, item_path)
                next
            }

            # 列表项是 map：key: value / key:
            if (rest ~ /^[^:]+:[ \t]/ || rest ~ /^[^:]+:$/) {
                p = index(rest, ":")
                k = trim(substr(rest, 1, p - 1))
                v = trim(substr(rest, p + 1))
                if (v == "") {
                    emit(item_path "." k, "")
                    push(key_col, item_path "." k)
                } else if (v ~ /^\[.*\]$/) {
                    emit_inline_list(item_path "." k, v)
                } else if (v ~ /^\{.*\}$/) {
                    emit_inline_map(item_path "." k, v)
                } else {
                    emit(item_path "." k, unquote(v))
                }
                # 同一 item 的后续键（缩进 key_col）归到 item_path 下
                push(key_col, item_path)
                next
            }

            # 标量列表项
            emit(item_path, unquote(rest))
            next
        }

        # ================= key: value =================
        p = index(content, ":")
        if (p == 0) {
            printf("第 %d 行：无法解析（缺少冒号）：%s\n", line_no, content) > "/dev/stderr"
            err = 1; exit 1
        }
        key = trim(substr(content, 1, p - 1))
        val = trim(substr(content, p + 1))

        if (key == "") {
            printf("第 %d 行：key 为空\n", line_no) > "/dev/stderr"
            err = 1; exit 1
        }

        pop_deeper(indent)
        full = join_path(cur_path(), key)

        if (val == "") {
            emit(full, "")
            push(indent + 1, full)
        } else if (val ~ /^\[.*\]$/) {
            emit_inline_list(full, val)
            push(indent + 1, full)
        } else if (val ~ /^\{.*\}$/) {
            emit_inline_map(full, val)
        } else {
            emit(full, unquote(val))
        }
    }

    END {
        if (err) exit 1
        # 列表长度统一在末尾输出，保证每个 path 只出现一次
        for (p in list_len) print p ".__len" "\t" list_len[p]
    }
    ' "$infile" > "$outfile"
}

# -----------------------------------------------------------------------------
# 读取接口
# -----------------------------------------------------------------------------

__DK_YAML_DATA=()
__DK_YAML_LOADED=0

yaml_load() {
    local f="$1"
    __DK_YAML_DATA=()
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        __DK_YAML_DATA+=("$line")
    done < "$f"
    __DK_YAML_LOADED=1
}

yaml_get() {
    local path="$1" default="${2:-}"
    local line
    for line in "${__DK_YAML_DATA[@]:-}"; do
        case "$line" in
            "$path"$'\t'*)
                printf '%s' "${line#*$'\t'}"
                return 0
                ;;
        esac
    done
    printf '%s' "$default"
}

yaml_has() {
    local path="$1"
    local line
    for line in "${__DK_YAML_DATA[@]:-}"; do
        case "$line" in
            "$path"$'\t'*) return 0 ;;
        esac
    done
    return 1
}

yaml_len() {
    local n
    n="$(yaml_get "$1.__len" "")"
    printf '%s' "${n:-0}"
}

yaml_list() {
    local path="$1"
    local n i
    n="$(yaml_len "$path")"
    for ((i = 0; i < n; i++)); do
        printf '%s\n' "$(yaml_get "${path}[$i]")"
    done
}

yaml_keys() {
    local prefix="$1"
    local line rest key
    for line in "${__DK_YAML_DATA[@]:-}"; do
        case "$line" in
            "$prefix".*)
                rest="${line#"$prefix".}"
                rest="${rest%%$'\t'*}"
                key="${rest%%.*}"
                key="${key%%\[*}"
                [ -n "$key" ] && printf '%s\n' "$key"
                ;;
        esac
    done | sort -u
}

yaml_dump() {
    printf '%s\n' "${__DK_YAML_DATA[@]:-}"
}
